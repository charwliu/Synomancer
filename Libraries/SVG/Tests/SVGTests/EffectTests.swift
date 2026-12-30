import Foundation
import GraphicsCore
@_spi(MVG) import SVG
import XCTest

@MainActor
final class EffectTests: XCTestCase {
    private func scene(_ xml: String, bytes: Int = 67_108_864) throws -> SVGScene {
        let source = "<svg width='200' height='100'>\(xml)</svg>"
        let doc = try SVGDocument(data: Data(source.utf8), source: "a.svg", limits: SVGLimits(surfaceBytes: bytes))
        let result = try doc.scene()
        for stream in [result.commands] + Array(result.definitions.values) {
            var stack: [String] = []
            for op in stream {
                switch op {
                case .push: stack.append("push")
                case .pop: XCTAssertEqual(stack.popLast(), "push")
                case .beginGroup(let g):
                    stack.append("group")
                    for k in [g.clip, g.mask].compactMap({ $0 }) { XCTAssertNotNil(result.definitions[k]) }
                case .endGroup: XCTAssertEqual(stack.popLast(), "group")
                case .pattern(_, _, let k, _, _): XCTAssertNotNil(result.definitions[k])
                default: break
                }
            }
            XCTAssertTrue(stack.isEmpty)
        }
        return result
    }

    private func groups(_ scene: SVGScene) -> [SVGGroup] {
        scene.commands.compactMap { if case .beginGroup(let g) = $0 { return g }; return nil }
    }

    func testCircleClipUsesReferenceBoxAndConstrainsTransformedHits() throws {
        let result = try scene("""
        <rect id="fill" transform="translate(10 5)" width="50" height="40" clip-path="circle()"/>
        <rect id="stroke" x="70" y="5" width="40" height="40" stroke-width="10" stroke="red"
              clip-path="stroke-box circle()"/>
        <svg x="125" y="10" width="60" height="60" viewBox="20 30 60 60">
          <rect id="viewport" x="20" y="30" width="60" height="60" clip-path="circle() view-box"/>
        </svg>
        """)
        let bounds = try groups(result).compactMap { group -> Rect2D? in
            guard let clip = group.clip, case .path(let path, _, _)? = result.definitions[clip]?.first,
                  clip.node.hasPrefix("circle-clip") else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        XCTAssertEqual(bounds.map(\.size.width), [40, 50, 60])
        XCTAssertEqual(bounds.map(\.origin), [Point2D(x: 5, y: 0), Point2D(x: 65, y: 0), Point2D(x: 20, y: 30)])
        XCTAssertNil(result.hitTest(.init(x: 12, y: 8)))
        XCTAssertEqual(result.hitTest(.init(x: 35, y: 25))?.instance.node, "fill")
        XCTAssertEqual(result.hitTest(.init(x: 155, y: 40))?.instance.node, "viewport")
    }

    func testCircleClipDefaultsToStrokeBoxAndResolvesSVGBoxAliases() throws {
        for (clip, diameter) in [
            ("circle()", 80.0), ("circle() stroke-box", 80), ("border-box circle()", 80), ("circle() margin-box", 80),
            ("circle() fill-box", 60), ("content-box circle()", 60), ("circle() padding-box", 60),
        ] {
            let drawing = try scene("""
            <rect id="box" x="30" y="30" width="60" height="60" stroke="blue" stroke-width="20"
                  clip-path="\(clip)"/>
            """)
            let key = try XCTUnwrap(groups(drawing).first?.clip, clip)
            guard case .path(let path, _, _)? = drawing.definitions[key]?.first else {
                XCTFail("Missing circle for \(clip)")
                continue
            }
            let bounds = try PathMeasure(path, tolerance: 0.05).bounds
            XCTAssertEqual(bounds.size, .init(width: diameter, height: diameter), clip)
            XCTAssertEqual(bounds.origin, .init(x: 60 - diameter / 2, y: 60 - diameter / 2), clip)
            XCTAssertEqual(drawing.hitTest(.init(x: 34, y: 34))?.instance.node, diameter == 80 ? "box" : nil, clip)
        }
    }

    func testCircleClipStrokeBoxUsesSegmentCapGeometry() throws {
        for (cap, diameter) in [("butt", 52.0), ("round", 56.0), ("square", 64.0)] {
            for shape in ["line x1='36' y1='36' x2='84' y2='72'", "path d='M36 36 L84 72'"] {
                let drawing = try scene("""
                <\(shape) clip-path="circle() stroke-box" stroke="blue" stroke-width="20"
                    stroke-linecap="\(cap)" stroke-miterlimit="10" stroke-dasharray="5 10"/>
                """)
                let clip = try XCTUnwrap(groups(drawing).first?.clip, cap)
                guard case .path(let path, _, _)? = drawing.definitions[clip]?.first else {
                    XCTFail("Missing circle for \(cap)")
                    continue
                }
                let bounds = try PathMeasure(path, tolerance: 0.05).bounds
                // The 48 by 36 segment has unit tangent (0.8, 0.6).
                XCTAssertEqual(bounds.origin, .init(x: 60 - diameter / 2, y: 54 - diameter / 2), cap)
                XCTAssertEqual(bounds.size, .init(width: diameter, height: diameter), cap)
            }
            let point = try scene("""
            <path d="M60 54 L60 54" stroke="blue" stroke-width="20" stroke-linecap="\(cap)"
                  clip-path="circle() stroke-box"/>
            """)
            let key = try XCTUnwrap(groups(point).first?.clip, cap)
            let commands = try XCTUnwrap(point.definitions[key], cap)
            if cap == "butt" {
                XCTAssertTrue(commands.isEmpty)
            } else if case .path(let path, _, _)? = commands.first {
                let bounds = try PathMeasure(path, tolerance: 0.05).bounds
                XCTAssertEqual(bounds, .init(origin: .init(x: 50, y: 44), size: .init(width: 20, height: 20)), cap)
            } else {
                XCTFail("Missing circle for zero-length \(cap) segment")
            }
        }
    }

    func testCircleClipStrokeBoxMapsNonScalingSegmentCapsFromViewport() throws {
        for (cap, radius) in [("butt", 19.0), ("round", 15 + 4 * sqrt(2.0)), ("square", 23.0)] {
            let drawing = try scene("""
            <g transform="matrix(2 -1 1 1 -23 72)">
              <path d="M32 24 L62 54" clip-path="circle() stroke-box" stroke="blue" stroke-width="24"
                    stroke-linecap="\(cap)" vector-effect="non-scaling-stroke"/>
            </g>
            """)
            let clip = try XCTUnwrap(groups(drawing).first?.clip, cap)
            guard case .path(let path, _, _)? = drawing.definitions[clip]?.first else {
                XCTFail("Missing circle for \(cap)")
                continue
            }
            // The line is horizontal in the viewport. The inverse matrix's first
            // row is (1/3, -1/3), so a 12-unit half-width projects to 4, 4√2 or 8.
            let bounds = try PathMeasure(path, tolerance: 0.05).bounds
            XCTAssertEqual(bounds.origin.x, 47 - radius, accuracy: 1e-10, cap)
            XCTAssertEqual(bounds.origin.y, 39 - radius, accuracy: 1e-10, cap)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10, cap)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10, cap)
        }
    }

    func testCircleClipStrokeBoxMapsNonScalingEllipseStrokeFromViewport() throws {
        for (shape, transform, x, y, radius) in [
            ("circle r='12'", "scale(2 4)", 30.0, 25.0, 14.5),
            ("ellipse rx='8' ry='18'", "matrix(2 -1 1 1 2 46)", 50.0, 36.0, 8 + 4 * sqrt(2.0)),
            ("ellipse rx='18' ry='7'", "matrix(2 -1 1 1 2 46)", 50.0, 36.0, 7 + 4 * sqrt(5.0)),
        ] {
            let width = shape.hasPrefix("circle") ? 20 : 24
            let drawing = try scene("""
            <g transform="\(transform)">
              <\(shape) cx="\(x)" cy="\(y)" stroke="blue" stroke-width="\(width)"
                   vector-effect="non-scaling-stroke" clip-path="circle() stroke-box"/>
            </g>
            """)
            let clip = try XCTUnwrap(groups(drawing).first?.clip, shape)
            guard case .path(let path, _, _)? = drawing.definitions[clip]?.first else {
                XCTFail("Missing circle for \(shape)")
                continue
            }
            // Inverse shear rows are (1/3, -1/3) and (1/3, 2/3).
            // The viewport's 12-unit pen projects to 4√2 and 4√5 respectively.
            let bounds = try PathMeasure(path, tolerance: 0.05).bounds
            XCTAssertEqual(bounds.origin.x, x - radius, accuracy: 1e-10, shape)
            XCTAssertEqual(bounds.origin.y, y - radius, accuracy: 1e-10, shape)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10, shape)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10, shape)
        }
    }

    func testCircleClipStrokeBoxMapsNonScalingRectangleStrokeFromViewport() throws {
        for (width, height, corner, transform, join, radius) in [
            (24, 24, 0, "scale(2 4)", "miter", 15.0),
            (16, 36, 0, "matrix(2 -1 1 1 2 72)", "miter", 8 + 4 * sqrt(2.0)),
            (16, 36, 0, "matrix(2 -1 1 1 2 72)", "bevel", 8 + 4 * sqrt(2.0)),
            (36, 14, 5, "translate(240 0) scale(-1 1) matrix(2 -1 1 1 2 72)", "round", 7 + 4 * sqrt(5.0)),
        ] {
            let drawing = try scene("""
            <g transform="\(transform)">
              <rect x="\(50 - width / 2)" y="\(24 - height / 2)" width="\(width)" height="\(height)" rx="\(corner)"
                    stroke="blue" stroke-width="24" stroke-linejoin="\(join)" vector-effect="non-scaling-stroke"
                    clip-path="circle() stroke-box"/>
            </g>
            """)
            let clip = try XCTUnwrap(groups(drawing).first?.clip, join)
            guard case .path(let path, _, _)? = drawing.definitions[clip]?.first else {
                XCTFail("Missing rectangle clip for \(transform) / \(join)")
                continue
            }
            let bounds = try PathMeasure(path, tolerance: 0.05).bounds
            XCTAssertEqual(bounds.origin.x, 50 - radius, accuracy: 1e-10, join)
            XCTAssertEqual(bounds.origin.y, 24 - radius, accuracy: 1e-10, join)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10, join)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10, join)
        }
    }

    func testCircleClipStrokeBoxUnionsDisconnectedSegmentCaps() throws {
        for (cap, centerX, radius) in [("butt", 70.0, 26.0), ("round", 68.0, 28.0), ("square", 66.0, 32.0)] {
            let drawing = try scene("""
            <path d="M36 36 L84 72 M100 40 L100 68" stroke="blue" stroke-width="20"
                  stroke-linecap="\(cap)" stroke-miterlimit="10" stroke-dasharray="5 10"
                  clip-path="circle() stroke-box"/>
            """)
            let key = try XCTUnwrap(groups(drawing).first?.clip, cap)
            guard case .path(let path, _, _)? = drawing.definitions[key]?.first else {
                XCTFail("Missing circle for \(cap) segments")
                continue
            }
            let bounds = try PathMeasure(path, tolerance: 0.05).bounds
            // The oblique segment reaches farthest left; the vertical one reaches farthest right.
            XCTAssertEqual(bounds.origin, .init(x: centerX - radius, y: 54 - radius), cap)
            XCTAssertEqual(bounds.size, .init(width: 2 * radius, height: 2 * radius), cap)
        }
    }

    func testCircleClipStrokeBoxIncludesDescendantStrokes() throws {
        let drawing = try scene("""
        <defs><g id="target">
          <line x1="10" y1="35" x2="70" y2="35" stroke="blue" stroke-width="20"/>
          <rect x="70" y="45" width="10" height="20"/>
        </g></defs>
        <g clip-path="circle()"><g transform="translate(15 10)">
          <line x1="15" y1="40" x2="75" y2="40" stroke="blue" stroke-width="20"/>
        </g></g>
        <use href="#target" x="100" y="15" clip-path="circle() stroke-box"/>
        <use href="#target" x="100" y="15" clip-path="circle() fill-box"/>
        """)
        let bounds = try groups(drawing).map { group -> Rect2D in
            let key = try XCTUnwrap(group.clip)
            guard case .path(let path, _, _)? = drawing.definitions[key]?.first else {
                XCTFail("Missing circle for descendant geometry")
                return .init(origin: .init(x: 0, y: 0), size: .init(width: 0, height: 0))
            }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // The nested line contributes [30,90] × [40,60] to the first group.
        // The use target includes both the stroke and the unstroked rectangle.
        XCTAssertEqual(bounds.map(\.origin), [.init(x: 50, y: 40), .init(x: 25, y: 25), .init(x: 30, y: 35)])
        XCTAssertEqual(bounds.map(\.size), [.init(width: 20, height: 20), .init(width: 40, height: 40),
                                          .init(width: 30, height: 30)])
    }

    func testCircleClipStrokeBoxProjectsDescendantLineCaps() throws {
        let drawing = try scene("""
        <defs><line id="target" x1="40" y1="50" x2="80" y2="50" stroke="blue"
                    stroke-width="20" stroke-linecap="round" vector-effect="non-scaling-stroke"/></defs>
        <g clip-path="circle()">
          <g transform="translate(10 5)">
            <line x1="40" y1="50" x2="80" y2="50" stroke="blue" stroke-width="20" stroke-linecap="round"
                  transform="matrix(.6 .8 -.8 .6 60 -33)"/>
          </g>
        </g>
        <g clip-path="circle() stroke-box">
          <use href="#target" transform="matrix(1 .5 .5 1 -25 -30)" clip-path="circle()"/>
        </g>
        """)
        let circles = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        let rotated = try XCTUnwrap(circles.first)
        let sheared = try XCTUnwrap(circles.dropFirst().first)
        let instance = try XCTUnwrap(circles.dropFirst(2).first)
        // The transformed segment endpoints differ by (24,32) and (40,20).
        // Both round pens are disks of radius 10 in the outer group coordinates.
        XCTAssertEqual(rotated.origin.x, 44, accuracy: 1e-10)
        XCTAssertEqual(rotated.origin.y, 28, accuracy: 1e-10)
        XCTAssertEqual(rotated.size.width, 44, accuracy: 1e-10)
        XCTAssertEqual(sheared.origin, .init(x: 40, y: 30))
        XCTAssertEqual(sheared.size, .init(width: 40, height: 40))
        // The use instance has its own reference frame and an inverse-projected pen.
        XCTAssertEqual(instance.size.width, 20 * hypot(2.0 / 3, 4.0 / 3), accuracy: 1e-10)
    }

    func testCircleClipStrokeBoxProjectsDescendantEllipses() throws {
        let drawing = try scene("""
        <defs><ellipse id="target" rx="20" ry="10" stroke="blue" stroke-width="10"
                       vector-effect="non-scaling-stroke"/></defs>
        <g clip-path="circle()">
          <ellipse rx="30" ry="10" stroke="blue" stroke-width="10" transform="matrix(.6 .8 -.8 .6 64 50)"/>
        </g>
        <g clip-path="circle() stroke-box">
          <g transform="translate(10 5)"><use href="#target" transform="matrix(-1 0 1.5 3 54 45)"/></g>
        </g>
        <g clip-path="circle()"><circle r="12" transform="matrix(.6 0 .8 2 64 50)"/></g>
        """)
        let circles = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // Projected ellipse radii along X are sqrt(18² + 8²) and 25.
        // The projected strokes add 5 to each, and the unstroked circle projects to radius 12 along X.
        let radii = [sqrt(388.0) + 5, 30, 12]
        XCTAssertEqual(circles.count, radii.count)
        for (bounds, radius) in zip(circles, radii) {
            XCTAssertEqual(bounds.origin.x, 64 - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.origin.y, 50 - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10)
        }
    }

    func testCircleClipStrokeBoxProjectsDescendantRoundedRectangles() throws {
        let drawing = try scene("""
        <defs><rect id="target" x="-20" y="-10" width="40" height="20" rx="8" ry="6"
                    stroke="blue" stroke-width="10" vector-effect="non-scaling-stroke"/></defs>
        <g clip-path="circle()">
          <rect x="-30" y="-10" width="60" height="20" rx="8" ry="6" stroke="blue" stroke-width="10"
                transform="matrix(.6 .8 -.8 .6 64 50)"/>
        </g>
        <g clip-path="circle() stroke-box">
          <g transform="translate(10 5)"><use href="#target" transform="matrix(-1 0 1 3 54 45)"/></g>
        </g>
        <g clip-path="circle()">
          <rect x="-20" y="-10" width="40" height="20" rx="100" ry="6" transform="matrix(.6 0 .8 2 64 50)"/>
        </g>
        """)
        let circles = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // The X extents are 16.4 + sqrt(4.8² + 4.8²) + 5, 16 + 10 + 5,
        // and 3.2 + sqrt(12² + 4.8²). The last corner uses the clamped rx of 20.
        let radii = [21.4 + sqrt(46.08), 31.0, 3.2 + sqrt(167.04)]
        XCTAssertEqual(circles.count, radii.count)
        for (bounds, radius) in zip(circles, radii) {
            XCTAssertEqual(bounds.origin.x, 64 - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.origin.y, 50 - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10)
        }
    }

    func testCircleClipStrokeBoxProjectsDescendantSharpRectangleJoins() throws {
        let clippedMiter = 25.2 + 4.5 * sqrt(2.0)
        // Rotation gives the fill an X extent of 24. Each join adds its own
        // support: 4.8 for bevel, 6 for round, and 8.4 for an intact miter.
        let cases = [
            ("bevel", 4.0, 28.8), ("round", 4.0, 30.0), ("miter", 4.0, 32.4),
            ("miter", 1.25, 28.8), ("miter-clip", 1.25, clippedMiter), ("arcs", 1.25, clippedMiter),
        ]
        let rotated = cases.map { join, limit, _ in """
        <g clip-path="circle()">
          <rect x="-24" y="-12" width="48" height="24" stroke="blue" stroke-width="12"
                stroke-linejoin="\(join)" stroke-miterlimit="\(limit)" transform="matrix(.6 .8 -.8 .6 64 50)"/>
        </g>
        """ }.joined()
        let drawing = try scene(rotated + """
        <defs><rect id="target" x="-20" y="-12" width="40" height="24" stroke="blue" stroke-width="10"
                    stroke-linejoin="bevel" vector-effect="non-scaling-stroke"/></defs>
        <g clip-path="circle() stroke-box">
          <g transform="translate(10 5)"><use href="#target" transform="matrix(-1 .75 .5 1 54 45)"/></g>
        </g>
        """)
        let circles = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // In viewport units the reflected bevel adds 5 * (2 / sqrt(5)) to the X extent of 26.
        let radii = cases.map { $0.2 } + [26 + 2 * sqrt(5.0)]
        XCTAssertEqual(circles.count, radii.count)
        for (bounds, radius) in zip(circles, radii) {
            XCTAssertEqual(bounds.origin.x, 64 - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.origin.y, 50 - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10)
        }
    }

    func testCircleClipStrokeBoxProjectsDescendantPolylineAndPolygonStrokes() throws {
        let miterClip = 15.4 + 3.75 * sqrt(2.0)
        let cases = [("bevel", "butt", 4.0), ("round", "round", 4.0), ("miter", "square", 4.0), ("miter-clip", "butt", 1.25)]
        let open = cases.map { join, cap, limit in """
        <g clip-path="circle()">
          <polyline points="-24,0 24,0 24,24" stroke="blue" stroke-width="10" stroke-linejoin="\(join)"
                    stroke-linecap="\(cap)" stroke-miterlimit="\(limit)" transform="matrix(.6 .8 -.8 .6 64 50)"/>
        </g>
        """ }.joined()
        let drawing = try scene(open + """
        <defs><polygon id="target" points="0,0 24,0 0,12 0,0" stroke="blue" stroke-width="10"
                       stroke-linejoin="bevel" stroke-linecap="square" vector-effect="non-scaling-stroke"/></defs>
        <g clip-path="circle() stroke-box">
          <g transform="translate(10 5)"><use href="#target" transform="matrix(-1 0 1 2 66 37)"/></g>
        </g>
        """)
        let circles = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // The open strokes have X extrema of ±18.4, ±19.4, and ±21.4 before
        // the clipped miter, whose right extent is reduced while its butt caps stay fixed.
        // In the reflected polygon, Y runs from 37 to 66 + 15 / sqrt(13).
        let expected = [
            (64.0, 57.7, 18.4), (64.0, 57.2, 19.4), (64.0, 57.2, 21.4),
            (64 + (miterClip - 18.4) / 2, 57.7, (miterClip + 18.4) / 2),
            (70 + 5 / sqrt(5.0) - 5 / sqrt(13.0), 51.5 + 7.5 / sqrt(13.0), 14.5 + 7.5 / sqrt(13.0)),
        ]
        XCTAssertEqual(circles.count, expected.count)
        for (bounds, (x, y, radius)) in zip(circles, expected) {
            XCTAssertEqual(bounds.origin.x, x - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.origin.y, y - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10)
        }
    }

    func testAffineObjectBoxFilterUsesProjectedRegionAndPrimitiveUnits() throws {
        let drawing = try scene("""
        <defs>
          <filter id="base" x="0" y="0" width="1" height="1" primitiveUnits="objectBoundingBox">
            <feOffset dx=".25" dy=".5"/>
          </filter>
          <filter id="f" href="#base"/>
        </defs>
        <g filter="url(#f)" clip-path="circle() stroke-box">
          <polygon points="0,0 40,0 0,30" transform="matrix(.6 .8 -.8 .6 64 20)"
                   stroke="blue" stroke-width="8" stroke-linejoin="round"/>
        </g>
        """)
        let group = try XCTUnwrap(groups(drawing).first { !$0.filters.isEmpty })
        // The three vertices span [40,88] x [20,52], excluding the stroke.
        XCTAssertEqual(group.region, Rect2D(origin: .init(x: 40, y: 20), size: .init(width: 48, height: 32)))
        guard case .offset(let delta) = group.filters.first else { return XCTFail("Missing offset") }
        XCTAssertEqual(delta, Point2D(x: 12, y: 16))
    }

    func testAffineObjectBoxMaskKeepsStrokeClipAndHitsIndependent() throws {
        let drawing = try scene("""
        <defs>
          <mask id="m" maskUnits="objectBoundingBox" maskContentUnits="objectBoundingBox"
                x="0" y="0" width="1" height=".5">
            <rect width="1" height="1" fill="white"/>
          </mask>
          <polygon id="triangle" points="0,0 40,0 0,30" stroke="blue" stroke-width="8" stroke-linejoin="round"/>
        </defs>
        <g mask="url(#m)" clip-path="circle() stroke-box">
          <use href="#triangle" transform="matrix(.6 .8 -.8 .6 64 20)"/>
        </g>
        """)
        let group = try XCTUnwrap(groups(drawing).first { $0.mask != nil })
        guard let key = group.mask, let stream = drawing.definitions[key], stream.count >= 2,
              case .beginGroup(let crop) = stream[0], case .push(_, let map) = stream[1],
              let clip = group.clip, case .path(let path, _, _)? = drawing.definitions[clip]?.first
        else { return XCTFail("Missing mask mapping or stroke clip") }
        // Projected vertices (64,20), (88,52), (40,38). Only the clip includes the pen.
        XCTAssertEqual(crop.region, Rect2D(origin: .init(x: 40, y: 20), size: .init(width: 48, height: 16)))
        XCTAssertEqual([map.a, map.b, map.c, map.d, map.tx, map.ty], [48, 0, 0, 32, 40, 20])
        XCTAssertEqual(try PathMeasure(path, tolerance: 0.05).bounds.size.width, 40, accuracy: 1e-10)
        // Mask transparency does not exclude a point inside the clip.
        XCTAssertNotNil(drawing.hitTest(.init(x: 64, y: 39)))
        XCTAssertNil(drawing.hitTest(.init(x: 43, y: 38)))
    }

    func testAffineObjectBoxClipUsesProjectedFillForHits() throws {
        let drawing = try scene("""
        <defs>
          <clipPath id="top" clipPathUnits="objectBoundingBox"><rect width="1" height=".5"/></clipPath>
          <clipPath id="left" clipPathUnits="objectBoundingBox"><rect width=".5" height="1"/></clipPath>
          <polygon id="triangle" points="0,0 40,0 0,30" stroke="blue" stroke-width="8" stroke-linejoin="round"/>
        </defs>
        <g clip-path="circle() stroke-box"><g clip-path="url(#top)">
          <use href="#triangle" transform="matrix(.6 .8 -.8 .6 64 20)"/>
        </g></g>
        <g transform="translate(80 0)" clip-path="url(#left)">
          <path id="arch" d="M0 0 Q0 40 40 0 Z" transform="matrix(1 0 1 1 40 30)"/>
        </g>
        """)
        // The transformed triangle spans y=20...52. The arch spans
        // x=40...80 before translation. Both probes lie inside each shape.
        XCTAssertNotNil(drawing.hitTest(.init(x: 64, y: 35)))
        XCTAssertNil(drawing.hitTest(.init(x: 64, y: 37)))
        XCTAssertEqual(drawing.hitTest(.init(x: 139, y: 36))?.instance.node, "arch")
        XCTAssertNil(drawing.hitTest(.init(x: 141, y: 36)))
    }

    func testCircleClipFillBoxProjectsAffineGeometry() throws {
        let drawing = try scene("""
        <defs><polygon id="triangle" points="0,0 40,0 0,30" stroke="blue"
                       stroke-width="8" stroke-linejoin="round"/></defs>
        <g clip-path="circle() stroke-box"><g clip-path="circle() fill-box">
          <use href="#triangle" transform="matrix(.6 .8 -.8 .6 64 20)"/>
        </g></g>
        <g clip-path="content-box circle()">
          <path d="M0 0 Q0 40 40 0 Z" transform="matrix(1 0 1 1 40 30)"/>
        </g>
        <g clip-path="circle() padding-box">
          <circle r="12" transform="matrix(.6 0 .8 2 64 50)" stroke="blue" stroke-width="6"/>
        </g>
        """)
        let boxes = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // The triangle spans y=20...52. Only the outer circle includes
        // the four-unit pen radius. The ellipse projects to 12*hypot(.6,.8).
        XCTAssertEqual(boxes.count, 4)
        for (box, expected) in zip(boxes, [(64.0, 36.0, 20.0), (64, 36, 16), (60, 40, 10), (64, 50, 12)]) {
            XCTAssertEqual(box.origin.x, expected.0 - expected.2, accuracy: 1e-10)
            XCTAssertEqual(box.origin.y, expected.1 - expected.2, accuracy: 1e-10)
            XCTAssertEqual(box.size.width, 2 * expected.2, accuracy: 1e-10)
            XCTAssertEqual(box.size.height, 2 * expected.2, accuracy: 1e-10)
        }
    }

    func testCircleClipStrokeBoxProjectsUnstrokedGeometry() throws {
        let drawing = try scene("""
        <defs><polygon id="triangle" points="0,0 40,0 0,30"/></defs>
        <g clip-path="circle()"><use href="#triangle" transform="matrix(.6 .8 -.8 .6 64 20)"/></g>
        <g clip-path="circle() stroke-box">
          <path d="M0 0 Q0 40 40 0 Z" transform="matrix(1 0 1 1 40 30)"/>
        </g>
        """)
        let boxes = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // Triangle vertices (64,20), (88,52), (40,38). The sheared arch
        // maps to (40+80t-40t², 30+80t(1-t)), with maximum y at t=1/2.
        XCTAssertEqual(boxes.count, 2)
        for (box, expected) in zip(boxes, [(48.0, 20.0, 32.0), (50, 30, 20)]) {
            XCTAssertEqual(box.origin.x, expected.0, accuracy: 1e-10)
            XCTAssertEqual(box.origin.y, expected.1, accuracy: 1e-10)
            XCTAssertEqual(box.size.width, expected.2, accuracy: 1e-10)
            XCTAssertEqual(box.size.height, expected.2, accuracy: 1e-10)
        }
    }

    func testCircleClipStrokeBoxProjectsStraightPathContours() throws {
        let drawing = try scene("""
        <path d="M40 50 H88 V74" stroke="blue" stroke-width="10" stroke-linecap="square"
              clip-path="circle() stroke-box"/>
        <g clip-path="circle() stroke-box">
          <path d="M-24 0 H24 V24" stroke="blue" stroke-width="10" stroke-linecap="square"
                transform="matrix(.6 .8 -.8 .6 64 50)"/>
        </g>
        <g clip-path="circle()">
          <path d="M-20 0 H20 V10 M0 -10 h10" stroke="blue" stroke-width="4"
                stroke-linejoin="bevel" transform="translate(64 50)"/>
        </g>
        """)
        // The local L spans [35,93] × [45,79].
        // Project the outer square-cap and miter vertices. The rotated L
        // spans x = 64 ± 21.4 and y = 50 + [-26.2, 40.6].
        // The two butt-capped subpaths span [-20,22] × [-12,10] before translation.
        let expected = [(64.0, 62.0, 17.0), (64.0, 57.2, 21.4), (65.0, 49.0, 11.0)]
        let keys = groups(drawing).compactMap(\.clip)
        XCTAssertEqual(keys.count, expected.count)
        for (key, (x, y, radius)) in zip(keys, expected) {
            guard case .path(let circle, _, _)? = drawing.definitions[key]?.first else {
                return XCTFail("Missing circle")
            }
            let bounds = try PathMeasure(circle, tolerance: 0.05).bounds
            XCTAssertEqual(bounds.origin.x, x - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.origin.y, y - radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-10)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-10)
        }
    }

    func testCircleClipStrokeBoxProjectsDescendantBezierStrokes() throws {
        let caps = ["butt", "round", "square"]
        let open = caps.map { cap in """
        <g clip-path="circle()">
          <path d="M-14.4 19.2 Q-19.2 -14.4 14.4 -19.2" fill="none" stroke="blue" stroke-width="10"
                stroke-linecap="\(cap)" transform="matrix(.6 .8 -.8 .6 64 50)"/>
        </g>
        """ }.joined()
        let drawing = try scene(open + """
        <defs><path id="curve" d="M1 -17 C8.5 -9.5 -11 -2 -12 0 L23 14" fill="none" stroke="blue"
                    stroke-width="10" stroke-linejoin="miter-clip" stroke-miterlimit="1.125"
                    vector-effect="non-scaling-stroke"/></defs>
        <g clip-path="circle() stroke-box">
          <g transform="translate(10 5)"><use href="#curve" transform="matrix(-1 0 1 2 54 50)"/></g>
        </g>
        """)
        let circles = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        // In the target axes the quadratic is (-24,0), (0,-24), (24,0).
        // Its outer minimum Y is -12 - 5. The cap gives the upper support.
        var expected = [5 / sqrt(2.0), 5.0, 5 * sqrt(2.0)].map { top in
            (64.0, 50 + (top - 17) / 2, (top + 17) / 2)
        }
        // The cubic joins a line with tangents (3,4) and (-3,4). The
        // clipped outer miter reaches X = 12 + 5 * 1.125 in the target axes.
        expected.append((61.3125, 53.5, 20.3125))
        XCTAssertEqual(circles.count, expected.count)
        for (bounds, (x, y, radius)) in zip(circles, expected) {
            XCTAssertEqual(bounds.origin.x, x - radius, accuracy: 1e-9)
            XCTAssertEqual(bounds.origin.y, y - radius, accuracy: 1e-9)
            XCTAssertEqual(bounds.size.width, 2 * radius, accuracy: 1e-9)
            XCTAssertEqual(bounds.size.height, 2 * radius, accuracy: 1e-9)
        }
    }

    func testCircleClipStrokeBoxBoundsCollinearBeziersWithinVisitBudget() throws {
        let path = String(repeating: "M0 0 Q.25 0 1 0 ", count: 120)
        let drawing = try scene("""
        <g clip-path="circle()">
          <path d="\(path)" fill="none" stroke="blue" stroke-width="10000"
                transform="matrix(.6 .8 -.8 .6 60 50)"/>
        </g>
        """)
        let clip = try XCTUnwrap(groups(drawing).first?.clip)
        guard case .path(let circle, _, _)? = drawing.definitions[clip]?.first else {
            return XCTFail("Missing circle")
        }
        // A monotone collinear quadratic has a straight butt-ended outline.
        // The shorter projected box side is 0.8 + 10000 * 0.6.
        let bounds = try PathMeasure(circle, tolerance: 0.05).bounds
        XCTAssertEqual(bounds.origin.x, 60.3 - 3000.4, accuracy: 1e-9)
        XCTAssertEqual(bounds.origin.y, 50.4 - 3000.4, accuracy: 1e-9)
        XCTAssertEqual(bounds.size.width, 6000.8, accuracy: 1e-9)
        XCTAssertEqual(bounds.size.height, 6000.8, accuracy: 1e-9)
    }

    func testCircleClipStrokeBoxProjectsDescendantArcJoins() throws {
        // After reflection and shear, the controls of the two quadratics
        // are (-30,16), (-12,16), (0,0), (12,16), (30,16).
        let drawing = try scene("""
        <g clip-path="circle()">
          <path d="M38 8 Q20 8 0 0 Q-4 8 -22 8" transform="matrix(-1 0 1 2 64 40)"
                fill="none" stroke="blue" stroke-width="10" stroke-linejoin="arcs"
                vector-effect="non-scaling-stroke"/>
        </g>
        <g clip-path="circle() stroke-box" transform="translate(2 3)">
          <path d="M-90 48 C-54 48 -24 32 0 0 C24 32 54 48 90 48"
                transform="translate(64 50) rotate(90) scale(.3333333333333333)"
                fill="none" stroke="blue" stroke-width="30" stroke-linejoin="arcs"/>
        </g>
        """)
        let boxes = try groups(drawing).compactMap { group -> Rect2D? in
            guard let key = group.clip, case .path(let path, _, _)? = drawing.definitions[key]?.first else { return nil }
            return try PathMeasure(path, tolerance: 0.05).bounds
        }
        XCTAssertEqual(boxes.count, 2)
        let bounds = try XCTUnwrap(boxes.first)
        // Endpoint speed is 40, normal acceleration is 28.8. The two
        // outer circles meet on the symmetry axis, above the bevel.
        let radius = 1600.0 / 28.8
        let tip = -0.6 * radius + sqrt(pow(radius - 5, 2) - pow(0.8 * radius, 2))
        XCTAssertEqual(bounds.origin.x, 64 - (21 - tip) / 2, accuracy: 1e-9)
        XCTAssertEqual(bounds.origin.y, 40 + tip, accuracy: 1e-9)
        XCTAssertEqual(bounds.size.width, 21 - tip, accuracy: 1e-9)
        XCTAssertEqual(bounds.size.height, 21 - tip, accuracy: 1e-9)
        // Degree elevation preserves the curve. A quarter turn swaps the axes.
        let rotated = try XCTUnwrap(boxes.last)
        XCTAssertEqual(rotated.origin.x, 64 - 21, accuracy: 1e-9)
        XCTAssertEqual(rotated.origin.y, 50 - (21 - tip) / 2, accuracy: 1e-9)
        XCTAssertEqual(rotated.size.width, 21 - tip, accuracy: 1e-9)
        XCTAssertEqual(rotated.size.height, 21 - tip, accuracy: 1e-9)
    }

    func testCircleClipStrokeBoxProjectsDescendantBezierPointCaps() throws {
        // In the clip axes the quadratic runs from (-24,0) to (24,0)
        // through control (0,-24). Its lower Y bound with the pen is -17.
        let path = "M-14.4 19.2 Q-19.2 -14.4 14.4 -19.2"
        let rotation = "matrix(.6 .8 -.8 .6 64 50)"
        let cases = [
            // A move alone adds no cap. A zero edge before the curve
            // shares its butt cap and must not turn into a separate dot.
            ("butt", "M90 90 M-14.4 19.2 L-14.4 19.2 Q-19.2 -14.4 14.4 -19.2",
             rotation, "none", 5 / sqrt(2.0)),
            ("butt", path + " M8 6 L8 6", rotation, "none", 10.0),
            ("round", "M8 6 Q8 6 8 6 " + path, rotation, "none", 15.0),
            ("square", path + " M4 3 L4 3 M8 6 C8 6 8 6 8 6", rotation, "none", 17.0),
            ("square", "M24 0 Q-12 -12 -24 0 M5 5 L5 5", "matrix(-1 0 1 2 64 50)", "non-scaling-stroke", 15.0),
        ]
        for (cap, data, transform, effect, upper) in cases {
            let drawing = try scene("""
            <g clip-path="circle() stroke-box">
              <path d="\(data)" transform="\(transform)" stroke="blue" fill="none"
                    stroke-width="10" stroke-linecap="\(cap)" vector-effect="\(effect)"/>
            </g>
            """)
            let key = try XCTUnwrap(groups(drawing).first?.clip)
            guard case .path(let circle, _, _)? = drawing.definitions[key]?.first else {
                return XCTFail("Missing circle")
            }
            let bounds = try PathMeasure(circle, tolerance: 0.05).bounds
            let diameter = upper + 17
            XCTAssertEqual(bounds.origin.x, 64 - diameter / 2, accuracy: 1e-9, data)
            XCTAssertEqual(bounds.origin.y, 33, accuracy: 1e-9, data)
            XCTAssertEqual(bounds.size.width, diameter, accuracy: 1e-9, data)
            XCTAssertEqual(bounds.size.height, diameter, accuracy: 1e-9, data)
        }
    }

    func testAffineFloodTileExpansionLimits() throws {
        func draw(_ width: Int, _ transform: String) throws -> SVGScene {
            try scene("""
            <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="\(width)" height="8">
              <feFlood width="4" height="4"/>
              <feOffset dx="1" dy="1"/>
              <feTile/>
            </filter>
            <rect width="10" height="8" transform="\(transform)" filter="url(#f)"/>
            """)
        }
        let expanded = try draw(1024, "skewX(20)")
        XCTAssertTrue(groups(expanded).isEmpty)
        let paths = expanded.commands.compactMap { command -> Int? in
            if case .path(let path, _, _) = command { return path.count }
            return nil
        }
        XCTAssertEqual(paths, [512 * 5])
        for drawing in [try draw(1028, "skewX(20)"), try draw(40, "scale(2)")] {
            XCTAssertEqual(groups(drawing).first?.filterOptions.tiles.count, 1)
        }
    }

    func testTileUsesDeclaredInputPeriodAndClippedOutput() throws {
        func group(_ attributes: String) throws -> SVGGroup {
            let drawing = try scene("""
            <filter id="f" filterUnits="userSpaceOnUse" x="10" y="10" width="30" height="20">
              <feFlood x="8" y="12" width="6" height="6"/>
              <feOffset dx="1"/>
              <feTile \(attributes)/>
              <feFlood result="later"/>
            </filter>
            <rect width="30" height="20" filter="url(#f)"/>
            """)
            return try XCTUnwrap(groups(drawing).first)
        }
        func tile(_ attributes: String) throws -> SVGTile {
            try XCTUnwrap(group(attributes).filterOptions.tiles.values.first)
        }
        let partial = try tile("x='14' height='9'")
        XCTAssertEqual(partial.input, .init(origin: .init(x: 8, y: 12), size: .init(width: 6, height: 6)))
        XCTAssertEqual(partial.output, .init(origin: .init(x: 14, y: 10), size: .init(width: 26, height: 9)))
        XCTAssertEqual(try tile("in='later'").input, partial.input)
        let empty = try group("width='-1'")
        XCTAssertTrue(empty.filterOptions.tiles.isEmpty)
        XCTAssertTrue(empty.filters.contains {
            if case .colorMatrix(let values) = $0 { return values.allSatisfy { $0 == 0 } }
            return false
        })
    }

    func testTurbulenceStitchParametersAndLimits() throws {
        func drawing(seed: String, frequency: String, bytes: Int = 67_108_864) throws -> SVGScene {
            try scene("""
            <filter id="f" filterUnits="userSpaceOnUse" x="2" y="4" width="20" height="10">
              <feTurbulence seed="\(seed)" baseFrequency="\(frequency)" numOctaves="100"
                            stitchTiles="stitch"/>
            </filter>
            <rect width="20" height="10" filter="url(#f)"/>
            """, bytes: bytes)
        }
        let first = try XCTUnwrap(groups(drawing(seed: "-20", frequency: ".12 .21")).first?.filterOptions.turbulence[0])
        let second = try XCTUnwrap(groups(drawing(seed: "21", frequency: ".12 .21")).first?.filterOptions.turbulence[0])
        XCTAssertEqual(first.octaves, 9)
        XCTAssertEqual(first.period, .init(2, 2))
        XCTAssertEqual(first.table, second.table)
        XCTAssertEqual(first.gradientX, second.gradientX)
        XCTAssertEqual(first.gradientY, second.gradientY)
        for input in [(frequency: "1e12", bytes: 67_108_864), (frequency: ".12 .21", bytes: 9_000)] {
            XCTAssertThrowsError(try drawing(seed: "0", frequency: input.frequency, bytes: input.bytes)) {
                guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testConvolutionDefaultDivisorAndKernelLimits() throws {
        let drawing = try scene("""
        <filter id="f">
          <feConvolveMatrix order="3 1" kernelMatrix=".1 .2 -.3" divisor="0" result="edge"/>
          <feConvolveMatrix order="2 1" kernelMatrix="2 3" in="edge"/>
        </filter>
        <rect width="70" height="40" filter="url(#f)"/>
        """)
        let filter = try XCTUnwrap(groups(drawing).first)
        let kernels = filter.filterOptions.convolutions
        XCTAssertEqual(kernels[0]?.weights, [-0.3, 0.2, 0.1])
        XCTAssertEqual(kernels[1]?.weights, [0.6, 0.4])
        XCTAssertThrowsError(try scene("""
        <filter id="f"><feConvolveMatrix order="17 17" kernelMatrix="1"/></filter>
        <rect width="70" height="40" filter="url(#f)"/>
        """)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }

    func testFilterTemplateChainsAndInvalidReferences() throws {
        let drawing = try scene("""
        <filter id="base" filterUnits="userSpaceOnUse" x="8" y="12" width="50" height="24">
          <feOffset dx="6"/>
        </filter>
        <filter id="middle" href="#base" height="20"><title>Metadata</title></filter>
        <filter id="inherited" href="#middle" x="2"/>
        <filter id="replaced" href="#inherited"><feOffset dy="3"/></filter>
        <rect width="70" height="40" filter="url(#inherited)"/>
        <rect width="70" height="40" filter="url(#replaced)"/>
        """)
        let filters = groups(drawing)
        XCTAssertEqual(filters.count, 2)
        for filter in filters {
            XCTAssertEqual(filter.region, .init(origin: .init(x: 2, y: 12), size: .init(width: 50, height: 20)))
        }
        guard case let .offset(first)? = filters.first?.filters.first,
              case let .offset(second)? = filters.last?.filters.first else { return XCTFail("Expected offset primitives") }
        XCTAssertEqual(first, .init(x: 6, y: 0))
        XCTAssertEqual(second, .init(x: 0, y: 3))
        XCTAssertThrowsError(try scene("""
        <filter id="a" href="other.svg#b"/>
        <rect width="10" height="10" filter="url(#a)"/>
        """)) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
    }

    func testNestedBoundaryGridChecksBothScaledInsets() throws {
        for (width, height, transform, pen, covered) in [
            (20, 25, "scale(2 1)", 1.0, true),
            (20, 25, "scale(2 1)", 1.5, false),
            (40, 5, "translate(0 25) scale(1 -5)", 0.5, false),
            (40, 5, "translate(0 25) scale(1 -5)", 0.25, true)
        ] {
            let drawing = try scene("""
                <pattern id="p" width="\(width)" height="\(height)" patternUnits="userSpaceOnUse"
                         patternTransform="\(transform)">
                  <rect width="\(width)" height="\(height)" fill="none" stroke="red" stroke-width="\(pen)"/>
                </pattern>
                <pattern id="q" width="40" height="25" patternUnits="userSpaceOnUse">
                  <rect width="40" height="25" fill="url(#p)" stroke="blue" stroke-width="2"/>
                </pattern>
                <rect width="80" height="50" fill="url(#q)"/>
                """)
            let command = try XCTUnwrap(drawing.commands.first { if case .pattern = $0 { true } else { false } })
            guard case .pattern(let path, _, let id, let tile, let mapping) = command else { return XCTFail() }
            // Two rows and two columns plus one cell of padding on each side.
            var budget = 16
            let grid = try drawing.boundaryGrid(path, content: id, tile: tile, mapping: mapping,
                                                limit: 16, budget: &budget)
            XCTAssertEqual(grid?.cells, covered ? 16 : nil, "\(transform) pen=\(pen)")
            XCTAssertEqual(budget, covered ? 0 : 16)
        }
    }

    func testBoundaryGridRequiresExactQuarterTurns() throws {
        for angle in ["450", "-270", "89.999999999", "90.000000001"] {
            let drawing = try scene("""
                <pattern id="p" width="20" height="20" patternUnits="userSpaceOnUse"
                         patternTransform="rotate(\(angle) 10 10)">
                  <rect width="20" height="20" fill="none" stroke="green"/>
                </pattern>
                <rect width="40" height="40" fill="url(#p)"/>
                """)
            let command = try XCTUnwrap(drawing.commands.first { if case .pattern = $0 { true } else { false } })
            guard case .pattern(let path, _, let id, let tile, let mapping) = command else { return XCTFail() }
            var budget = 16
            let grid = try drawing.boundaryGrid(path, content: id, tile: tile, mapping: mapping,
                                                limit: 16, budget: &budget)
            if angle == "450" || angle == "-270" {
                XCTAssertEqual(mapping, Affine2D(a: 0, b: 1, c: -1, d: 0, tx: 20, ty: 0))
                XCTAssertEqual(grid?.cells, 16)
            } else {
                XCTAssertNotEqual(mapping.a, 0)
                XCTAssertNil(grid)
                XCTAssertEqual(budget, 16)
            }
        }
    }

    func testTransposedNestedBoundaryGrid() throws {
        // The outer quarter turn maps the inner vertical inset to twice
        // its width on x. Only the first frame fits the opaque 1-unit rim.
        for (width, height, scale, covered) in [
            (12.5, 20, "scale(2 1)", true),
            (25.0, 10, "scale(1 2)", false)
        ] {
            let drawing = try scene("""
                <pattern id="p" width="25" height="20" patternUnits="userSpaceOnUse"
                         patternTransform="translate(40 0) rotate(90) scale(1 2)">
                  <rect width="\(width)" height="\(height)" transform="\(scale)" fill="none" stroke="red"/>
                </pattern>
                <pattern id="q" width="40" height="25" patternUnits="userSpaceOnUse">
                  <rect width="40" height="25" fill="url(#p)" stroke="blue" stroke-width="2"/>
                </pattern>
                <rect width="80" height="50" fill="url(#q)"/>
                """)
            let command = try XCTUnwrap(drawing.commands.first { if case .pattern = $0 { true } else { false } })
            guard case .pattern(let path, _, let id, let tile, let mapping) = command else { return XCTFail() }
            var budget = 16
            let grid = try drawing.boundaryGrid(path, content: id, tile: tile, mapping: mapping,
                                                limit: 16, budget: &budget)
            XCTAssertEqual(grid?.cells, covered ? 16 : nil, scale)
            XCTAssertEqual(budget, covered ? 0 : 16)
        }
    }

    func testRectangularPatternRespectsCellAndTargetBounds() throws {
        let source = try scene("""
            <pattern id="p" x="1.25" y="2.5" width="5.5" height="4" patternUnits="userSpaceOnUse">
              <rect x="3" y="1" width="4" height="2" fill="red"/>
            </pattern>
            <rect x="5" y="4" width="6" height="3" fill="url(#p)"/>
            """)
        func fills(_ scene: SVGScene, budget: inout Int) throws -> [[PathElement2D]]? {
            for command in scene.commands {
                if case .pattern(let path, _, let id, let tile, let mapping) = command {
                    return try scene.rectangularPattern(path, content: id, tile: tile, toUser: mapping, budget: &budget)?
                        .map { $0.0 }
                }
            }
            XCTFail("Expected pattern command")
            return nil
        }
        var budget = 100
        let rectangles = try XCTUnwrap(fills(source, budget: &budget))
        XCTAssertEqual(rectangles, [
            [.move(.init(x: 5, y: 4)), .line(.init(x: 6.75, y: 4)), .line(.init(x: 6.75, y: 5.5)),
             .line(.init(x: 5, y: 5.5)), .close],
            [.move(.init(x: 9.75, y: 4)), .line(.init(x: 11, y: 4)), .line(.init(x: 11, y: 5.5)),
             .line(.init(x: 9.75, y: 5.5)), .close]
        ])
        XCTAssertLessThan(budget, 100)
        budget = 1
        XCTAssertNil(try fills(source, budget: &budget))
        let overlapping = try scene("""
            <pattern id="p" width="5.5" height="4" patternUnits="userSpaceOnUse">
              <rect width="6" height="3" fill="red"/>
              <rect x="3" y="1" width="4" height="2" fill="green"/>
            </pattern>
            <rect x="5" y="4" width="6" height="3" fill="url(#p)"/>
            """)
        budget = 100
        XCTAssertNil(try fills(overlapping, budget: &budget))
    }

    func testPatternTemplateAndPerObjectBinding() throws {
        let result = try scene("""
        <pattern id="base" width="25%" height="50%" viewBox="0 0 10 10" preserveAspectRatio="none">
          <rect width="10" height="10" fill="red"/>
        </pattern>
        <pattern id="p" href="#base" patternTransform="translate(.25 0)"/>
        <g fill="url(#p)"><rect x="10" width="80" height="40" fill-opacity=".5"/>
        <rect x="100" width="40" height="20"/></g>
        """)
        let maps = result.commands.compactMap { op -> Affine2D? in
            guard case let .pattern(_, _, k, tile, map) = op else { return nil }
            XCTAssertEqual(tile.size, Size2D(width: 0.25, height: 0.5))
            guard case .push(_, let transform) = result.definitions[k]?.first else { XCTFail(); return nil }
            XCTAssertEqual(transform.a, 0.025, accuracy: 1e-8)
            XCTAssertEqual(transform.d, 0.05, accuracy: 1e-8)
            return map
        }
        XCTAssertEqual(maps.map(\.tx), [30, 110])
        XCTAssertEqual(maps.map(\.d), [40, 20])
        XCTAssertEqual(groups(result).first?.opacity, 0.5)
        XCTAssertNotNil(result.hitTest(.init(x: 11, y: 1)))
    }

    func testPatternViewBoxFitsInUserSpace() throws {
        let drawing = try scene("""
        <pattern id="p" x=".25" y=".25" width=".5" height=".5"
                 patternContentUnits="objectBoundingBox" viewBox="10 20 10 10">
          <rect x="10" y="20" width="10" height="10"/>
        </pattern>
        <rect x="10" y="5" width="80" height="40" fill="url(#p)"/>
        """)
        for command in drawing.commands {
            guard case .pattern(_, _, let key, _, let placement) = command else { continue }
            guard case .push(_, let contents) = drawing.definitions[key]?.first else {
                return XCTFail("Missing pattern contents")
            }
            let map = try Geometry64.compose(placement, contents)
            XCTAssertEqual(map.a, 2, accuracy: 1e-9)
            XCTAssertEqual(map.d, 2, accuracy: 1e-9)
            XCTAssertEqual(map.tx + map.a * 10, 40, accuracy: 1e-9)
            XCTAssertEqual(map.ty + map.d * 20, 15, accuracy: 1e-9)
            return
        }
        XCTFail("Expected a pattern command")
    }

    func testPatternTransformOriginUsesItsReferenceSpace() throws {
        let drawing = try scene("""
        <style>#box { transform-origin: 75% bottom; }</style>
        <pattern id="box" width=".5" height=".5" patternTransform="scale(2)" transform-origin="center">
          <rect width="8" height="4"/>
        </pattern>
        <pattern id="user" patternUnits="userSpaceOnUse" width="20" height="20"
                 patternTransform="scale(2)" transform-origin="top right">
          <rect width="8" height="4"/>
        </pattern>
        <rect x="10" y="5" width="80" height="40" fill="url(#box)"/>
        <rect x="100" y="5" width="80" height="40" fill="url(#user)"/>
        """)
        let maps = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        XCTAssertEqual(maps.map(\.tx), [-50, -200])
        XCTAssertEqual(maps.map(\.ty), [-35, 0])
    }

    func testShapeFillBoxOriginUsesLocalGeometry() throws {
        let drawing = try scene("""
        <defs>
          <path id="arch" d="M20 20 Q40 60 60 20Z" stroke="blue" stroke-width="8"
                style="transform-box: fill-box; transform-origin: 25% bottom" transform="scale(2)"/>
        </defs>
        <use href="#arch" x="80"/>
        <ellipse id="oval" cx="35" cy="60" rx="10" ry="6" transform-box="content-box"
                 transform-origin="center" transform="scale(2)"/>
        <rect id="default" x="100" y="10" width="20" height="10" transform-box="fill-box"
              transform="scale(.5)"/>
        """)
        var maps = [String: Affine2D]()
        for command in drawing.commands {
            if case .push(let key, let map) = command { maps[key.node] = map }
        }
        // The quadratic reaches y=40, not the control point's y=60.
        XCTAssertEqual(maps["arch"]?.tx, -30)
        XCTAssertEqual(maps["arch"]?.ty, -40)
        XCTAssertEqual(maps["oval"]?.tx, -35)
        XCTAssertEqual(maps["oval"]?.ty, -60)
        XCTAssertEqual(maps["default"]?.tx, 50)
        XCTAssertEqual(maps["default"]?.ty, 5)
        XCTAssertNotNil(drawing.hitTest(.init(x: 130, y: 10)))
        XCTAssertNil(drawing.hitTest(.init(x: 130, y: 54)))
    }

    func testUseConicPatternUsesExactHostBounds() throws {
        // Both ellipse projections have radius hypot(20, 48) = 52. The
        // rounded rectangle adds the support of its inner 2 × 2 rectangle.
        for (shape, matrix, rx, ry) in [
            ("circle r='4'", "5 12 -12 5", 52.0, 52.0),
            ("ellipse rx='4' ry='2'", "-5 12 24 10", 52, 52),
            ("rect x='-5' y='-3' width='10' height='6' rx='4' ry='2'", "5 12 24 10", 81, 74),
        ] {
            let drawing = try scene("""
            <pattern id="p" width=".25" height="1" patternContentUnits="objectBoundingBox">
              <rect width=".125" height="1"/>
            </pattern>
            <defs><g id="motif">
              <\(shape) transform="matrix(\(matrix) 100 90)" fill="none"/>
              <rect x="90" y="80" width="20" height="20" fill="context-fill"/>
            </g></defs>
            <use href="#motif" fill="url(#p)"/>
            """)
            let maps = drawing.commands.compactMap { command -> Affine2D? in
                guard case .pattern(_, _, _, _, let map) = command else { return nil }
                return map
            }
            let map = try XCTUnwrap(maps.first)
            XCTAssertEqual([map.a, map.d, map.tx, map.ty], [2 * rx, 2 * ry, 100 - rx, 90 - ry], shape)
        }
    }

    func testContextStrokeLineOrigin() throws {
        let drawing = try scene("""
        <pattern id="p" width="1" height="1" patternContentUnits="objectBoundingBox">
          <rect width="1" height="1" fill="red" stroke="none"/>
        </pattern>
        <defs>
          <path id="line" d="M40 32 H56" fill="none" stroke="context-fill" stroke-width="8"
                transform-box="stroke-box" transform="scale(2)"/>
          <g id="pair">
            <use href="#line" fill="context-fill"/>
            <rect x="44" y="40" width="8" height="8" fill="none"/>
          </g>
        </defs>
        <use href="#pair" fill="url(#p)"/>
        <use href="#line" x="80" fill="url(#p)"/>
        """)
        let maps = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        // Only the pair has a nonempty host. Scaling about (40,28) moves the
        // centerline to y=36. The host union [40,72] × [36,48] maps back to
        // [40,56] × [32,38] in the line's local coordinates.
        XCTAssertEqual(maps.count, 1)
        let map = try XCTUnwrap(maps.first)
        XCTAssertEqual([map.a, map.d, map.tx, map.ty], [16, 6, 40, 32])
    }

    func testUsePatternPaintSharesHostBoundsAndPhase() throws {
        let drawing = try scene("""
        <pattern id="fill" width=".25" height=".5" patternContentUnits="objectBoundingBox">
          <rect width=".125" height=".25"/>
        </pattern>
        <pattern id="stroke" patternUnits="userSpaceOnUse" width="8" height="6">
          <rect width="4" height="3"/>
        </pattern>
        <defs><g id="motif" transform="translate(2 4)">
          <rect width="20" height="10" fill="context-fill" stroke="context-stroke" stroke-width="2"/>
          <rect width="10" height="10" transform="translate(30 0) scale(2 1)" fill="context-fill" stroke="none"/>
        </g></defs>
        <use href="#motif" x="10" y="5" fill="url(#fill)" stroke="url(#stroke)"/>
        """)
        let maps = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        XCTAssertEqual(maps.map(\.a), [50, 1, 25])
        XCTAssertEqual(maps.map(\.d), [10, 1, 10])
        XCTAssertEqual(maps.map(\.tx), [0, -2, -15])
        XCTAssertEqual(maps.map(\.ty), [0, -4, 0])
        XCTAssertEqual(groups(drawing).filter { $0.mask != nil }.count, 1)
        XCTAssertNotNil(drawing.hitTest(.init(x: 13, y: 10)))
        XCTAssertNotNil(drawing.hitTest(.init(x: 43, y: 10)))
    }

    func testNestedUseForwardsPatternAndResolvesHostFallbackColor() throws {
        let drawing = try scene("""
        <pattern id="p" width=".5" height=".5"><rect width="1" height="1"/></pattern>
        <defs>
          <rect id="shape" width="12" height="8" fill="context-fill" stroke="none"/>
          <g id="pair">
            <use href="#shape" x="10" fill="context-stroke"/>
            <use href="#shape" x="30" fill="context-stroke"/>
          </g>
          <path id="line" d="M0 0 H12" fill="none" stroke="context-fill" color="green"/>
        </defs>
        <use href="#pair" fill="none" stroke="url(#p)"/>
        <use href="#line" y="40" fill="url(#p) currentColor" color="red"/>
        """)
        let maps = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        XCTAssertEqual(maps.map(\.a), [32, 32])
        XCTAssertEqual(maps.map(\.tx), [0, -20])
        let fallback = drawing.commands.compactMap { command -> ColorValue? in
            guard case .path(_, let paint, _) = command, case .color(let color)? = paint.stroke else { return nil }
            return color
        }
        XCTAssertEqual(fallback.map(\.channels), [.init(1, 0, 0, 1)])
    }

    func testMarkerContextPatternsRetainHostCoordinatesForBothChannels() throws {
        let drawing = try scene("""
        <pattern id="fill" width=".5" height=".5" patternContentUnits="objectBoundingBox">
          <rect width=".25" height=".25" fill="red"/>
        </pattern>
        <pattern id="stroke" patternUnits="userSpaceOnUse" width="8" height="6" patternTransform="translate(3 4)">
          <rect width="4" height="3" fill="blue"/>
        </pattern>
        <marker id="m" markerUnits="userSpaceOnUse" orient="90" markerWidth="16" markerHeight="16">
          <g transform="translate(2 3)">
            <rect width="8" height="7" fill="context-fill" stroke="context-stroke" stroke-width="2"/>
          </g>
        </marker>
        <path d="M10 15H50V35Z" fill="url(#fill)" stroke="url(#stroke)" marker-start="url(#m)"/>
        """)
        let maps = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        guard maps.count == 4 else { return XCTFail("Both channels should produce host and marker patterns") }
        func apply(_ t: Affine2D, to point: Point2D) -> Point2D {
            Point2D(x: t.a * point.x + t.c * point.y + t.tx,
                    y: t.b * point.x + t.d * point.y + t.ty)
        }
        func assertSamePhase(_ position: Point2D) {
            // The marker rotates around the host's first vertex. Its group
            // then translates by (2, 3) in the marker coordinate system.
            for i in 0..<2 {
                let inside = apply(maps[i+2], to: position)
                let host = apply(maps[i], to: position)
                XCTAssertEqual(10 - (inside.y + 3), host.x, accuracy: 1e-8)
                XCTAssertEqual(15 + (inside.x + 2), host.y, accuracy: 1e-8)
            }
        }
        assertSamePhase(.init(x: 0, y: 0))
        assertSamePhase(.init(x: 0.25, y: 0.75))
    }

    func testPatternStrokeUsesSingleAlphaMask() throws {
        let result = try scene("""
        <pattern id="p" patternUnits="userSpaceOnUse" width="10" height="5"><circle r="2"/></pattern>
        <path d="M0 5L100 5" stroke="url(#p)" stroke-width="4" stroke-opacity=".6" fill="none"/>
        """)
        let group = try XCTUnwrap(groups(result).first)
        XCTAssertEqual(group.opacity, 0.6)
        guard case .alpha = group.maskMode, let k = group.mask,
              case .path(_, let paint, _) = result.definitions[k]?.first,
              case .color(let c) = paint.stroke else { return XCTFail() }
        XCTAssertEqual(paint.style?.width, 4)
        XCTAssertEqual(c.channels.w, 1)
    }

    func testPatternTemplateCycleAndInvalidTargetsKeepLocalDefinition() throws {
        let drawing = try scene("""
        <pattern id="a" href="#b" patternUnits="userSpaceOnUse" width="8"/>
        <pattern id="b" href="#a" width="12" height="5"><rect width="5" height="5"/></pattern>
        <pattern id="missing" href="#absent" width=".1" height=".2"><circle r="2"/></pattern>
        <pattern id="wrong" href="#shape" width=".2" height=".3"><circle r="1"/></pattern>
        <rect id="shape" width="10" height="20" fill="url(#a)"/>
        <rect x="20" width="10" height="20" fill="url(#b)"/>
        <rect x="40" width="10" height="20" fill="url(#missing)"/>
        <rect x="60" width="10" height="20" fill="url(#wrong)"/>
        """)
        let tiles = drawing.commands.compactMap { command -> Size2D? in
            guard case .pattern(_, _, _, let tile, _) = command else { return nil }
            return tile.size
        }
        XCTAssertEqual(tiles, [.init(width: 8, height: 5), .init(width: 12, height: 5),
                               .init(width: 0.1, height: 0.2), .init(width: 0.2, height: 0.3)])
    }

    func testRecursivePatternContentUsesFallbackInEachTile() throws {
        let drawing = try scene("""
        <pattern id="base" patternUnits="userSpaceOnUse" width="10" height="8">
          <rect width="10" height="8" fill="url(#alias) red" stroke="green"/>
          <rect width="4" height="4" fill="url(#missing)"/>
        </pattern>
        <pattern id="alias" href="#base"/>
        <rect width="40" height="20" fill="url(#base)"/>
        <rect x="50" width="40" height="20" fill="url(#alias)"/>
        """)
        let keys = drawing.commands.compactMap { command -> SVGInstance? in
            guard case .pattern(_, _, let key, _, _) = command else { return nil }
            return key
        }
        XCTAssertEqual(keys.count, 2)
        for key in keys {
            let operations = try XCTUnwrap(drawing.definitions[key])
            let paints = operations.compactMap { command -> Paint? in
                guard case .path(_, let paint, _) = command else { return nil }
                return paint
            }
            XCTAssertEqual(paints.count, 1)
            guard case .color(let fill) = paints.first?.fill, case .color(let stroke) = paints.first?.stroke else {
                return XCTFail("The tile should keep its fallback fill and stroke")
            }
            XCTAssertEqual(fill.channels, .init(1, 0, 0, 1))
            XCTAssertEqual(stroke.channels, .init(0, 128.0 / 255, 0, 1))
        }
    }

    func testInvalidPatternUsesFallbackBeforeAllocatingSurfaces() throws {
        let drawing = try scene("""
        <pattern id="missing" patternUnits="userSpaceOnUse" width="10"><rect width="8" height="8"/></pattern>
        <pattern id="singular" patternTransform="scale(0)" width="1" height="1"><circle r="8"/></pattern>
        <pattern id="bbox" width="1" height="1"><circle r="8"/></pattern>
        <pattern id="external" href="never.svg#pattern"/>
        <rect width="10" height="10" fill="url(#missing)"/>
        <rect id="fallback" x="20" width="10" height="10" fill="url(#singular) red" fill-opacity=".5"
              stroke="url(#external)" stroke-width="0"/>
        <path d="M40 0V10" fill="none" stroke="url(#bbox) blue" stroke-width="3"/>
        """, bytes: 1)
        let paints = drawing.commands.compactMap { command -> Paint? in
            guard case .path(_, let paint, _) = command else { return nil }
            return paint
        }
        XCTAssertTrue(drawing.definitions.isEmpty)
        XCTAssertEqual(paints.count, 2)
        guard case .color(let fill) = paints.first?.fill, case .color(let stroke) = paints.last?.stroke else { return XCTFail() }
        XCTAssertEqual(fill.channels, .init(1, 0, 0, 0.5))
        XCTAssertEqual(stroke.channels, .init(0, 0, 1, 1))
        XCTAssertEqual(paints.last?.style?.width, 3)
        XCTAssertNil(drawing.hitTest(.init(x: 5, y: 5)))
        XCTAssertEqual(drawing.hitTest(.init(x: 25, y: 5))?.instance.node, "fallback")
    }

    func testGroupBoundsAndNestedClipHit() throws {
        let result = try scene("""
        <clipPath id="inner"><rect width=".4" height="1"/></clipPath>
        <clipPath id="outer" clipPathUnits="objectBoundingBox">
          <rect width=".6" height="1" clip-path="url(#inner)" fill="none"/>
          <rect x=".8" width=".2" height="1"/>
        </clipPath>
        <g transform="translate(10 0)" clip-path="url(#outer)">
          <rect width="50" height="20"/><rect transform="translate(50 0)" width="50" height="20"/>
        </g>
        """)
        XCTAssertNotNil(result.hitTest(.init(x: 45, y: 5)))
        XCTAssertNil(result.hitTest(.init(x: 55, y: 5)))
        XCTAssertNil(result.hitTest(.init(x: 85, y: 5)))
        XCTAssertNotNil(result.hitTest(.init(x: 105, y: 5)))
    }

    func testHiddenStrokeClipBox() throws {
        for (attributes, expands) in [
            ("visibility='hidden' stroke='blue'", true),
            ("visibility='collapse' stroke='blue'", true),
            ("visibility='hidden' stroke='none'", false),
            ("display='none' stroke='blue'", false)
        ] {
            let drawing = try scene("""
            <g clip-path="circle() stroke-box">
              <rect id="ink" x="20" y="20" width="40" height="40"/>
              <rect x="20" y="20" width="40" height="40" stroke-width="12"
                    aria-label="Hidden" \(attributes)/>
            </g>
            """)
            // Distances from (40,40) are 17√2 and 19√2. Only the first
            // is inside r=26, and both are outside the fill-only r=20.
            XCTAssertEqual(drawing.hitTest(.init(x: 23, y: 23))?.instance.node,
                           expands ? "ink" : nil, attributes)
            XCTAssertNil(drawing.hitTest(.init(x: 21, y: 21)), attributes)
            XCTAssertEqual(drawing.hitTest(.init(x: 40, y: 40))?.instance.node, "ink")
            XCTAssertTrue(drawing.accessibility.isEmpty)
        }
    }

    func testHiddenGeometryAffectsObjectBoundsWithoutContributingClipInkOrHits() throws {
        for visibility in ["hidden", "collapse"] {
            let result = try scene("""
            <defs>
              <filter id="flood" filterUnits="userSpaceOnUse" width="200" height="100">
                <feFlood flood-color="red"/>
              </filter>
              <rect id="wide" width="20" height="20" filter="url(#flood)" aria-label="Hidden shape"/>
              <clipPath id="crop" clipPathUnits="objectBoundingBox">
                <rect x=".4" width=".2" height="1"/>
                <rect width="1" height="1" visibility="\(visibility)"/>
              </clipPath>
            </defs>
            <g transform="translate(10 0)" clip-path="url(#crop)" visibility="\(visibility)">
              <rect id="visible" width="50" height="20" visibility="visible"/>
              <use href="#wide" x="80"/>
              <rect x="140" width="20" height="20" display="none"/>
            </g>
            """)
            XCTAssertEqual(result.hitTest(.init(x: 55, y: 10))?.instance.node, "visible", visibility)
            XCTAssertNil(result.hitTest(.init(x: 35, y: 10)), visibility)
            XCTAssertNil(result.hitTest(.init(x: 95, y: 10)), visibility)
            XCTAssertTrue(result.accessibility.isEmpty, visibility)
            XCTAssertEqual(groups(result).count, 1, visibility)
        }
    }

    func testClipRecoveryPreservesValidSilhouettesAndHitRegions() throws {
        let result = try scene(##"""
        <clipPath id="a" clip-path="url(#b)"><rect width="40" height="20"/></clipPath>
        <clipPath id="b">
          <image href="unavailable.png" width="100" height="20"/>
          <rect x="20" width="40" height="20" clip-path="url(#a)"/>
        </clipPath>
        <clipPath id="empty"><image href="unavailable.png"/></clipPath>
        <rect id="intersection" width="80" height="20" clip-path="url(#a)"/>
        <rect id="hidden" x="80" width="20" height="20" clip-path="url(#empty)"/>
        <rect id="missing-ref" x="110" width="20" height="20" clip-path="url(#missing)"/>
        <rect id="wrong-type" x="140" width="20" height="20" clip-path="url(#missing-ref)"/>
        """##)
        XCTAssertNil(result.hitTest(.init(x: 10, y: 10)))
        XCTAssertEqual(result.hitTest(.init(x: 30, y: 10))?.instance.node, "intersection")
        XCTAssertNil(result.hitTest(.init(x: 50, y: 10)))
        XCTAssertNil(result.hitTest(.init(x: 90, y: 10)))
        XCTAssertEqual(result.hitTest(.init(x: 120, y: 10))?.instance.node, "missing-ref")
        XCTAssertEqual(result.hitTest(.init(x: 150, y: 10))?.instance.node, "wrong-type")
        XCTAssertEqual(groups(result).compactMap(\.clip).count, 2)
        XCTAssertThrowsError(try scene("<rect width='1' height='1' clip-path='url(other.svg#c)'/>")) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
    }

    func testEmptyFilterOutputDoesNotRequireUnsupportedClip() throws {
        let result = try scene("""
        <filter id="empty" width="0"><feFlood/></filter>
        <rect width="50" height="50" filter="url(#empty)" clip-path="circle()"/>
        <rect id="visible" x="60" width="20" height="20"/>
        """)
        XCTAssertEqual(result.commands.filter { if case .path = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(result.hitTest(.init(x: 65, y: 5))?.instance.node, "visible")
    }

    func testMaskAndOrderedFilter() throws {
        let result = try scene("""
        <style>mask { mask-type:alpha } #target { mask:url(#m); filter:url(#fx); opacity:.75 }</style>
        <mask id="m" maskContentUnits="objectBoundingBox"><rect width="1" height=".5"/></mask>
        <filter id="fx" primitiveUnits="objectBoundingBox">
          <feGaussianBlur in="SourceGraphic" stdDeviation=".1 .2" result="blur"/>
          <feOffset in="blur" dx=".25" dy="-.5"/>
          <feColorMatrix values="1 0 0 0 0 0 1 0 0 0 0 0 1 0 0 0 0 0 1 0"/>
          <feBlend in2="blur" mode="screen"/>
        </filter>
        <rect id="target" x="10" width="80" height="20"/>
        """)
        let group = try XCTUnwrap(groups(result).first)
        XCTAssertEqual(group.opacity, 0.75)
        XCTAssertEqual(group.region.origin, Point2D(x: 2, y: -2))
        XCTAssertEqual(group.region.size.width, 96, accuracy: 1e-9)
        XCTAssertEqual(group.region.size.height, 24, accuracy: 1e-9)
        guard case .alpha = group.maskMode, let k = group.mask,
              let content = result.definitions[k], content.count >= 2, case .push(_, let map) = content[1],
              group.filters.count == 4, case .blur(8, 4) = group.filters[0],
              case .offset(let offset) = group.filters[1], case .colorMatrix(let matrix) = group.filters[2],
              case .blend(0, "screen") = group.filters[3] else { return XCTFail("mask/filter order") }
        XCTAssertEqual(offset, Point2D(x: 20, y: -10))
        XCTAssertEqual(matrix.count, 20)
        XCTAssertEqual(map.a, 80)
        XCTAssertEqual(map.d, 20)
        XCTAssertEqual(map.tx, 10)
    }

    func testEmptyMaskDropsVisualCommandsAndPreservesClipHit() throws {
        let lines = try scene("""
        <mask id="m"><rect width="200" height="100" fill="white"/></mask>
        <line x1="10" x2="100" y1="20" y2="20" stroke="green" stroke-width="4" mask="url(#m)"/>
        <line x1="10" x2="10" y1="20" y2="80" stroke="green" stroke-width="4" mask="url(#m)"/>
        """, bytes: 0)
        XCTAssertTrue(groups(lines).isEmpty)
        XCTAssertTrue(lines.definitions.isEmpty)
        XCTAssertFalse(lines.commands.contains { if case .path = $0 { return true }; return false })

        let clipped = try scene("""
        <mask id="m" maskUnits="userSpaceOnUse" height="0"><rect width="80" height="40" fill="white"/></mask>
        <clipPath id="clip"><rect width="40" height="40"/></clipPath>
        <rect width="80" height="40" clip-path="url(#clip)" mask="url(#m)"/>
        """)
        XCTAssertTrue(groups(clipped).isEmpty)
        XCTAssertNotNil(clipped.hitTest(.init(x: 20, y: 20)))
        XCTAssertNil(clipped.hitTest(.init(x: 60, y: 20)))
    }

    func testEmptyFilterConsumesGroupBeforeMaskValidation() throws {
        let drawing = try scene("""
        <filter id="empty" width="0"><feFlood/></filter>
        <rect width="80" height="40" filter="url(#empty)" mask="url(other.svg#m)"/>
        """)
        XCTAssertFalse(drawing.commands.contains { if case .path = $0 { return true }; return false })
        XCTAssertNotNil(drawing.hitTest(.init(x: 20, y: 20)))
    }

    func testInvalidLocalMasksAreTransparentAndExternalMasksAreRejected() throws {
        let drawing = try scene("""
        <rect id="wrong-kind" display="none" width="20" height="20"/>
        <rect width="20" height="20" mask="url(#missing)"/>
        <rect x="30" width="20" height="20" mask="url(#wrong-kind)"/>
        """, bytes: 0)
        XCTAssertTrue(groups(drawing).isEmpty)
        XCTAssertFalse(drawing.commands.contains { if case .path = $0 { return true }; return false })
        XCTAssertNotNil(drawing.hitTest(.init(x: 10, y: 10)))
        XCTAssertNotNil(drawing.hitTest(.init(x: 40, y: 10)))
        XCTAssertThrowsError(try scene("<rect width='20' height='20' mask='url(other.svg#m)'/>")) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
    }

    func testClosedMarkersAndArcVertices() throws {
        let result = try scene("""
        <marker id="arrow" orient="auto-start-reverse" markerWidth="4" markerHeight="4">
          <path d="M0 0L2 1L0 2Z" fill="context-stroke"/>
        </marker>
        <path style="marker:url(#arrow)" d="M10 10 L30 10 L30 30 Z" stroke="blue" stroke-width="2" paint-order="markers"/>
        <path marker="url(#arrow)" d="M10 50H30" stroke="blue"/>
        <path marker-mid="url(#arrow)" d="M60 10 A20 20 0 0 1 100 10 L120 10" stroke="red"/>
        """)
        let maps = result.commands.compactMap { op -> Affine2D? in
            if case .push(let k, let t) = op, k.node == "marker-placement" {
                return t
            }
            return nil
        }
        XCTAssertEqual(maps.map(\.tx), [10, 30, 30, 10, 100])
        // The closing tangent is -135°, the opening one 0°. Reverse only the start.
        for (index, sign) in [(0, -1.0), (3, 1.0)] {
            let map = try XCTUnwrap(maps.dropFirst(index).first)
            XCTAssertEqual(map.a, sign * sqrt(2 - sqrt(2.0)), accuracy: 1e-9)
            XCTAssertEqual(map.b, -sign * sqrt(2 + sqrt(2.0)), accuracy: 1e-9)
        }
        XCTAssertEqual(try XCTUnwrap(maps.dropFirst().first).b, sqrt(2), accuracy: 1e-9)
        let colors = result.commands.compactMap { op -> SIMD4<Double>? in
            if case .path(_, let p, _) = op, case .color(let v) = p.fill { return v.channels }
            return nil
        }
        XCTAssertEqual(colors.first, SIMD4(0, 0, 1, 1))
        XCTAssertEqual(groups(result).count, 5)
    }

    func testInvalidReferencesAndBudgets() throws {
        let externalPattern = "<pattern id='p' href='other.svg#p'/><rect width='4' height='4' fill='url(#p)'/>"
        XCTAssertThrowsError(try scene(externalPattern)) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try scene("<filter id='f'><feImage href='missing.png'/></filter><rect width='1' height='1' filter='url(#f)'/>"))
        let xml = "<filter id='f'><feOffset/></filter><rect width='100' height='50' filter='url(#f)'/>"
        XCTAssertThrowsError(try scene(xml, bytes: 57_599)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
        _ = try scene(xml, bytes: 57_600)
    }

    func testMarkerSkipsRecursivePlacementAndNonPositiveSize() throws {
        let result = try scene("""
        <marker id="a" markerUnits="invalid"><path d="M0 0H2" marker-end="url(#b)"/></marker>
        <marker id="b" markerUnits="userSpaceOnUse"><path d="M0 0H2" marker-end="url(#a)"/></marker>
        <marker id="empty" markerWidth="-3"><rect width="3" height="3"/></marker>
        <path id="host" d="M10 10H40V30H10Z" stroke="red" stroke-width="2"
              marker-start="url(#a)" marker-mid="url(#empty)" marker-end="url(#a)"/>
        """)
        let placements = result.commands.compactMap { command -> Double? in
            if case let .push(instance, transform) = command, instance.node == "marker-placement" {
                return transform.a
            }
            return nil
        }
        XCTAssertEqual(placements, [2, 1, 2, 1])
        XCTAssertEqual(result.hitTest(.init(x: 20, y: 20))?.instance.node, "host")
    }

    func testFilterTemplateCyclesKeepLocalDefinitionsAndAcyclicPrefix() throws {
        let drawing = try scene("""
        <filter id="self" href="#self"><feGaussianBlur stdDeviation="3"/></filter>
        <filter id="a" href="#b" x="0%"><feGaussianBlur stdDeviation="5"/></filter>
        <filter id="b" href="#a" width="25%"><feGaussianBlur stdDeviation="8"/></filter>
        <filter id="prefix" href="#a" y="0%"/>
        <rect width="20" height="20" filter="url(#self)"/>
        <rect x="40" width="20" height="20" filter="url(#prefix)"/>
        <rect x="80" width="20" height="20" filter="url(#b)"/>
        """)
        let filters = groups(drawing)
        XCTAssertEqual(filters.count, 3)
        for (group, expected) in zip(filters, [3.0, 5, 8]) {
            guard group.filters.count == 1, case .blur(let x, let y) = group.filters[0]
            else { return XCTFail("expected one local blur") }
            XCTAssertEqual(x, expected)
            XCTAssertEqual(y, expected)
        }
        let viaPrefix = try XCTUnwrap(filters.dropFirst().first)
        XCTAssertEqual(viaPrefix.region.origin, .init(x: 40, y: 0))
        XCTAssertEqual(viaPrefix.region.size.width, 24, accuracy: 1e-9)
        let throughB = try XCTUnwrap(filters.last)
        XCTAssertEqual(throughB.region.origin, .init(x: 78, y: -2))
        XCTAssertEqual(throughB.region.size.width, 5)
        let empty = try scene("""
        <filter id="a" href="#b"/><filter id="b" href="#a"/>
        <rect width="10" height="10" filter="url(#a)"/>
        """)
        XCTAssertTrue(try XCTUnwrap(groups(empty).first).filters.isEmpty)
    }

    func testOversizedBlurUsesBoundedInkAndKeepsSurfaceBudget() throws {
        let blur = """
        <filter id="f" filterUnits="userSpaceOnUse" x="-10000" y="-10000" width="100000" height="100000">
          <feGaussianBlur stdDeviation="2" x="0" y="0" width="100000" height="100000"/>
        </filter>
        <rect x="20" y="20" width="40" height="20" filter="url(#f)"/>
        """
        // Source, blur, and primitive subregion clipping each reserve a 56×36 surface.
        let budget = 56 * 36 * 4 * 3
        let group = try XCTUnwrap(groups(scene(blur, bytes: budget)).first)
        XCTAssertEqual(group.region, .init(origin: .init(x: 12, y: 12), size: .init(width: 56, height: 36)))
        let primitiveClip = try XCTUnwrap(group.filterOptions.composites[1]?.area)
        XCTAssertEqual(primitiveClip.origin, .init(x: 0, y: 0))
        for (source, limit) in [
            (blur, budget - 1),
            (blur.replacingOccurrences(of: "filter=\"url(#f)\"", with: "stroke=\"red\" filter=\"url(#f)\""), budget),
            (blur.replacingOccurrences(of: "</filter>", with: "<feOffset dx='1'/></filter>"), budget),
        ] {
            XCTAssertThrowsError(try scene(source, bytes: limit)) {
                guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testPaintBlurChainBudgetsOnlyTheExpandedPrimitive() throws {
        let svg = """
        <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="300" height="200">
          <feGaussianBlur in="FillPaint" stdDeviation="20" x="12" y="14" width="8" height="10" result="saved"/>
          <feFlood flood-color="blue"/>
          <feOffset in="saved" dx="3"/>
        </filter>
        <rect x="12" y="14" width="8" height="10" filter="url(#f)"/>
        """
        // Six outer surfaces and two small sampling surfaces. Selecting the
        // saved, cropped output is an alias and needs no additional surface.
        let budget = 300 * 200 * 4 * 6 + 132 * 134 * 4 * 2
        let drawing = try scene(svg, bytes: budget)
        let group = try XCTUnwrap(groups(drawing).first)
        XCTAssertEqual(group.region, .init(origin: .init(x: 0, y: 0), size: .init(width: 300, height: 200)))
        let input = try XCTUnwrap(group.filterOptions.inputDefinitions[0])
        guard case .beginGroup(let sampling)? = drawing.definitions[input]?.first else {
            return XCTFail("expected one expanded sampling surface")
        }
        XCTAssertEqual(sampling.region, .init(origin: .init(x: -50, y: -48), size: .init(width: 132, height: 134)))
        let area = Rect2D(origin: .init(x: 12, y: 14), size: .init(width: 8, height: 10))
        XCTAssertEqual(group.filterOptions.composites[1]?.area, area)
        XCTAssertEqual(group.filterOptions.references, [3: 1])
        XCTAssertEqual(group.filterOptions.composites[5]?.area, area)
        XCTAssertThrowsError(try scene(svg, bytes: budget - 1)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }
}

extension EffectTests {
    func testInheritedClipRuleAndDefaultMask() throws {
        let result = try scene("""
        <clipPath id="c" clip-rule="evenodd"><path d="M0 0H40V40H0Z M10 10H30V30H10Z"/></clipPath>
        <mask id="m"><rect width="40" height="40" fill="white"/></mask>
        <rect width="40" height="40" mask="url(#m)" clip-path="url(#c)"/>
        """)
        XCTAssertNil(result.hitTest(.init(x: 20, y: 20)))
        XCTAssertNotNil(result.hitTest(.init(x: 5, y: 5)))
        guard case .luminance = groups(result).first?.maskMode else { return XCTFail() }
    }

    func testGradientInMarkerCoordinates() throws {
        let result = try scene("""
        <linearGradient id="g" gradientUnits="userSpaceOnUse"><stop/><stop offset="1" stop-color="blue"/></linearGradient>
        <marker id="m" overflow="visible"><g transform="translate(1 0)">
          <rect width="2" height="2" fill="context-stroke"/></g></marker>
        <path d="M5 5H30" marker-end="url(#m)" stroke="url(#g)" stroke-width="2"/>
        """)
        let maps = result.commands.compactMap { op -> Affine2D? in
            if case .path(_, let p, _) = op, case .gradient(let gradient) = p.fill { return gradient.toUser }
            return nil
        }
        XCTAssertEqual(maps.first, Affine2D(a: 0.5, b: 0, c: 0, d: 0.5, tx: -16, ty: -2.5))
    }

    func testNestedDefinitionLimit() throws {
        let masks = (0...16).map {
            "<mask id='m\($0)'><rect width='5' height='5' mask='url(#m\($0 + 1))'/></mask>"
        }.joined()
        XCTAssertThrowsError(try scene(masks + "<rect width='5' height='5' mask='url(#m0)'/>")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }
}

extension EffectTests {
    func testTransformedPatternBudgetsItsOwnSurfaces() throws {
        let xml = """
        <filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="10" height="10"><feOffset/></filter>
        <pattern id="p" patternUnits="userSpaceOnUse" width="10" height="10">
          <rect width="10" height="10" filter="url(#f)"/>
        </pattern>
        <rect width="30" height="20" transform="scale(4)" fill="url(#p)"/>
        """
        // One 40x40 tile, filter source and one result, all RGBA8.
        XCTAssertThrowsError(try scene(xml, bytes: 19_199)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
        _ = try scene(xml, bytes: 19_200)
        let opacity = xml.replacingOccurrences(of: "filter=\"url(#f)\"", with: "opacity=\".5\"")
        _ = try scene(opacity, bytes: 12_800)
    }
}

extension EffectTests {
    func testFloodValidationAndSourceIndices() throws {
        func make(_ primitives: String) throws -> SVGScene {
            try scene("""
            <filter id="f">\(primitives)</filter>
            <rect width="40" height="20" filter="url(#f)"/>
            """)
        }
        let result = try make("""
        <feFlood flood-color="blue" flood-opacity=".25" result="c"/>
        <feBlend in2="SourceGraphic"/><feBlend in2="c"/>
        """)
        let steps = try XCTUnwrap(groups(result).first).filters
        guard steps.count == 4, case .offset(let p) = steps[0], p.x == 0, p.y == 0,
              case .colorMatrix(let matrix) = steps[1],
              case .blend(0, "normal") = steps[2], case .blend(1, "normal") = steps[3]
        else { return XCTFail("source and named results must stay distinct") }
        XCTAssertEqual(matrix[14], 1)
        XCTAssertEqual(matrix[19], 0.25)
        for invalid in ["<feFlood flood-opacity='bad'/>",
                        "<feFlood result='SourceGraphic'/>", "<feFlood result='FillPaint'/>",
                        String(repeating: "<feFlood/>", count: 65)] {
            XCTAssertThrowsError(try make(invalid))
        }
    }
}

extension EffectTests {
    func testBlendRetainsLinearInputOrder() throws {
        func build(_ attrs: String) throws -> SVGScene {
            try scene("""
            <filter id="f"><feFlood result="c"/><feBlend \(attrs)/></filter>
            <rect width="20" height="20" filter="url(#f)"/>
            """)
        }
        for mode in ["normal", "hue", "screen"] {
            let group = try XCTUnwrap(groups(build("mode='\(mode)' in='SourceGraphic' in2='c'")).first)
            XCTAssertEqual(group.filterOptions.references[2], 0)
            guard case .blend(1, let actual) = group.filters.last else { return XCTFail("lost backdrop index") }
            XCTAssertEqual(actual, mode)
        }
        let fallback = try XCTUnwrap(groups(build("mode='normal' in='SourceGraphic' in2='missing'")).first)
        guard case .blend(1, "normal") = fallback.filters.last else { return XCTFail("wrong implicit result") }
        XCTAssertThrowsError(try build("in2='c' color-interpolation-filters='bogus'"))
    }
}

extension EffectTests {
    func testColorMatrixVariantsAndLimits() throws {
        func matrix(_ attributes: String) throws -> [Double] {
            let result = try scene("""
            <filter id="f"><feColorMatrix \(attributes)/></filter>
            <rect width="20" height="20" filter="url(#f)"/>
            """)
            guard case .colorMatrix(let values) = groups(result).first?.filters.first else {
                throw SVGError.invalidDocument
            }
            return values
        }
        let identity = (0..<20).map { $0 % 6 == 0 ? 1.0 : 0.0 }
        for attrs in ["", "values=''", "type='saturate'", "type='hueRotate'", "type='hueRotate' values='-720'"] {
            XCTAssertEqual(try matrix(attrs), identity)
        }
        let gray = try matrix("type='saturate' values='0'")
        for i in [0, 5, 10] { XCTAssertEqual(Array(gray[i..<i+5]), [0.213, 0.715, 0.072, 0, 0]) }
        let inverted = try matrix("type='saturate' values='-0.5'")
        XCTAssertEqual(inverted[0], -0.1805, accuracy: 1e-12)
        XCTAssertEqual(inverted[1], 1.0725, accuracy: 1e-12)
        let saturated = try matrix("type='saturate' values='99999'")
        XCTAssertEqual(saturated[0], 78699.426, accuracy: 1e-8)
        XCTAssertEqual(saturated[1], -71498.57, accuracy: 1e-8)
        let hue = try matrix("type='hueRotate' values='-270'")
        XCTAssertEqual(hue[2], 1, accuracy: 1e-12)
        XCTAssertEqual(hue[10], -0.574, accuracy: 1e-12)
        XCTAssertEqual(try matrix("type='luminanceToAlpha'").suffix(5), [0.2125, 0.7154, 0.0721, 0, 0])
        let values = identity.enumerated().map { $0.offset == 4 ? "0.25" : String($0.element) }.joined(separator: " ")
        XCTAssertEqual(try matrix("type='unknown' values='\(values)'"), try matrix("values='\(values)'"))
        for attrs in ["type='unknown'", "type='saturate' values='2 3'",
                      "type='hueRotate' values='30 40'", "values='1 2'", "values='\(values) 2'"] {
            XCTAssertEqual(try matrix(attrs), identity)
        }
        let excessive = String(repeating: "1e100 ", count: 20)
        for attrs in ["values='\(excessive)'", "type='saturate' values='1e100'", "type='saturate' values='-1e100'"] {
            XCTAssertThrowsError(try matrix(attrs)) {
                guard case SVGError.limitExceeded = $0 else { return XCTFail("expected matrix coefficient limit") }
            }
        }
    }
}

extension EffectTests {
    func testGaussianArgumentsAndCSSLengths() throws {
        func make(_ filter: String) throws -> SVGScene {
            try scene("<rect width='40' height='20' filter='\(filter)'/>")
        }
        guard case .blur(let x, let y) = try groups(make("blur(1mm)")).first?.filters.first else {
            return XCTFail("missing CSS blur")
        }
        XCTAssertEqual(x, 96 / 25.4, accuracy: 1e-8)
        XCTAssertEqual(x, y)
        for value in ["blur(-1)", "blur(10%)", "blur(2 3)", "blur(auto)", "blur(2px) unknown(1px)"] {
            XCTAssertTrue(try groups(make(value)).isEmpty)
        }
        for value in ["-1", "1 -2", "1 2 3"] {
            let drawing = try scene("""
            <filter id="f"><feGaussianBlur stdDeviation="\(value)" result="r"/><feOffset in="r" dx="2"/></filter>
            <rect width="40" height="20" filter="url(#f)"/>
            """)
            let filters = try XCTUnwrap(groups(drawing).first?.filters)
            guard filters.count == 2, case .blur(0, 0) = filters[0], case .offset(let offset) = filters[1]
            else { return XCTFail("invalid blur must keep its named input") }
            XCTAssertEqual(offset, .init(x: 2, y: 0))
        }
    }
}

extension EffectTests {
    func testCSSFilterChainAndSurfaceBudget() throws {
        let rect = """
        <rect x="12" y="15" width="40" height="20"
              style="filter: blur(2px) contrast(150%) blur(1px) opacity(calc(1 / 2))"/>
        """
        // Five surfaces of 58 x 38 pixels instead of five padded viewports.
        let budget = 58 * 38 * 4 * 5
        let group = try XCTUnwrap(groups(scene(rect, bytes: budget)).first)
        XCTAssertEqual(group.region.origin, Point2D(x: 3, y: 6))
        XCTAssertEqual(group.region.size.width, 58)
        XCTAssertEqual(group.region.size.height, 38)
        XCTAssertThrowsError(try scene(rect, bytes: budget - 1))
        guard group.filters.count == 4, case .blur(2, 2) = group.filters[0],
              case .colorMatrix(let contrast) = group.filters[1],
              case .blur(1, 1) = group.filters[2],
              case .colorMatrix(let opacity) = group.filters[3] else { return XCTFail("filter order") }
        XCTAssertEqual(contrast[0], 1.5)
        XCTAssertEqual(contrast[4], -0.25)
        XCTAssertEqual(opacity[18], 0.5)
        let stroke = try scene("<rect width='40' height='20' stroke='red' filter='blur(1px)'/>")
        XCTAssertEqual(groups(stroke).first?.region.size.width, 206)
    }

    func testInvalidCSSFilterListPreservesUnfilteredObject() throws {
        for token in ["contrast(2) unknown() opacity()", "brightness(-1)", "opacity(1px)", "hue-rotate(1)",
                      "saturate(1 2)", "saturate(-.5)", "sepia(20%) trailing", "invert(1),blur()", "grayscale(30%"] {
            let drawing = try scene("<rect width='40' height='20' filter='\(token)'/>")
            XCTAssertTrue(groups(drawing).isEmpty, token)
            XCTAssertNotNil(drawing.hitTest(.init(x: 10, y: 10)), token)
        }
        let excessive = String(repeating: "blur() ", count: 65)
        XCTAssertThrowsError(try scene("<rect width='40' height='20' filter='\(excessive)'/>")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected filter list limit") }
        }
    }
}

extension EffectTests {
    func testDropShadowInputsAndBounds() throws {
        let xml = """
        <rect x="50" y="30" width="40" height="20" color="blue" font-size="20px"
              style="filter:opacity(.5) drop-shadow(-.5em 4px 2px currentColor) drop-shadow(red 3 -5)"/>
        """
        let group = try XCTUnwrap(groups(scene(xml)).first)
        // X support = 10 + 6 + 3, Y support = 4 + 6 + 5.
        XCTAssertEqual(group.region.origin, Point2D(x: 31, y: 15))
        XCTAssertEqual(group.region.size.width, 78)
        XCTAssertEqual(group.region.size.height, 50)
        guard group.filters.count == 8,
              case .blur(2, 2) = group.filters[1],
              case .offset(let p) = group.filters[2],
              case .colorMatrix(let blue) = group.filters[3],
              case .blend(0, "normal") = group.filters[4],
              case .blend(4, "normal") = group.filters[7] else { return XCTFail("wrong shadow chain") }
        XCTAssertEqual(p, Point2D(x: -10, y: 4))
        XCTAssertEqual(blue[14], 1)
        XCTAssertEqual(blue[18], 1)
        let circle = try scene("<circle cx='100' cy='50' r='30' filter='drop-shadow(0 0 2)'/>")
        let bounds = try XCTUnwrap(groups(circle).first?.region)
        XCTAssertEqual(bounds.size.width, 72, accuracy: 0.0001)
        XCTAssertEqual(bounds.size.height, 72, accuracy: 0.0001)
    }

    func testInvalidDropShadowAndExpandedLimit() throws {
        for value in ["", "3", "2 4 -1", "2 4 6 8", "blue 1px 2px red", "1 red 2", "10% 2", "2, 3", "auto 1"] {
            XCTAssertTrue(try groups(scene("<rect width='10' height='10' filter='drop-shadow(\(value))'/>")).isEmpty, value)
        }
        let chain = String(repeating: "drop-shadow(1 1 1) ", count: 16)
        XCTAssertThrowsError(try scene("<rect width='10' height='10' filter='\(chain)'/>")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected expanded step limit") }
        }
    }
}

extension EffectTests {
    func testMixedFilterGroupsAndReferences() throws {
        let result = try scene("""
        <filter id="first" x="0" y="0" width="1" height="1"><feOffset dx="2" result="x"/></filter>
        <filter id="second" filterUnits="userSpaceOnUse" x="0" y="0" width="80" height="40">
          <feOffset in="SourceGraphic" result="x"/><feBlend in2="x"/>
        </filter>
        <clipPath id="c"><rect width="50" height="20"/></clipPath>
        <rect x="10" width="60" height="20" opacity=".5" clip-path="url(#c)"
              style="filter: brightness(calc(1 / 2)) url('#first') blur(2px) opacity(.8) url(#second)"/>
        """)
        let chain = groups(result)
        XCTAssertEqual(chain.map(\.opacity), [0.5, 1, 1, 1])
        XCTAssertEqual(chain.map(\.region.size.width), [80, 72, 60, 60])
        XCTAssertEqual(chain.map(\.filters.count), [2, 2, 1, 1])
        XCTAssertNotNil(chain.first?.clip)
        XCTAssertTrue(chain.dropFirst().allSatisfy { $0.clip == nil })
        XCTAssertNotNil(result.hitTest(.init(x: 20, y: 10)))
        XCTAssertNil(result.hitTest(.init(x: 60, y: 10)))
    }

    func testFilterListLimitsAndScope() throws {
        func make(_ value: String, bytes: Int = 67_108_864) throws -> SVGScene {
            try scene("""
            <filter id="f"><feOffset result="local"/><feOffset in="local"/></filter>
            <filter id="bad"><feOffset in="local"/></filter>
            <rect width="10" height="10" filter="\(value)"/>
            """, bytes: bytes)
        }
        let pair = "url(#f) url(#f)"
        let cost = 2 * 12 * 12 * 4 * 3
        _ = try make(pair, bytes: cost)
        XCTAssertThrowsError(try make(pair, bytes: cost - 1))
        XCTAssertThrowsError(try make(String(repeating: "url(#f) ", count: 32) + "opacity(.5)")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("missing shared step limit") }
        }
        let separate = try XCTUnwrap(groups(make("url(#f) url(#bad)")).first)
        XCTAssertEqual(separate.filters.count, 1)
        XCTAssertTrue(separate.filterOptions.references.isEmpty)
        for filter in ["url(#f),url(#f)", "url(#f) blur(1px", "url(#f) junk opacity(.5)",
                       "grayscale(.5) url(#missing) opacity(.5)"] {
            XCTAssertTrue(try groups(make(filter)).isEmpty, filter)
        }
        for filter in ["opacity(.5) url(https://example.org/f.svg#f)",
                       "url(#missing) blur(-1) url(https://example.org/f.svg#f)"] {
            XCTAssertThrowsError(try make(filter)) {
                guard case SVGError.forbiddenResource = $0 else { return XCTFail("external filter reference") }
            }
        }
    }
}

extension EffectTests {
    func testSVGShadowDefaultsUnitsAndNamedResult() throws {
        func make(_ body: String, units: String = "userSpaceOnUse") throws -> [SVGFilter] {
            let doc = try scene("""
            <filter id="f" primitiveUnits="\(units)">\(body)</filter>
            <rect width="40" height="20" filter="url(#f)"/>
            """)
            return try XCTUnwrap(groups(doc).first).filters
        }
        let defaults = try make("<feDropShadow/>")
        guard defaults.count == 5, case .offset(let source) = defaults[0], source == Point2D(x: 0, y: 0),
              case .blur(2, 2) = defaults[1], case .offset(let shift) = defaults[2],
              case .colorMatrix(let tint) = defaults[3], case .blend(0, "normal") = defaults[4]
        else { return XCTFail("initial shadow") }
        XCTAssertEqual(shift, Point2D(x: 2, y: 2))
        XCTAssertEqual([tint[4], tint[9], tint[14], tint[18]], [0, 0, 0, 1])

        let chain = try make("""
        <feOffset dx="20%" dy=".25" result="a"/>
        <feDropShadow in="a" stdDeviation=".1 .3" dx="-.25" dy=".2"
                      color="blue" flood-color="currentColor" flood-opacity=".5" result="b"/>
        <feOffset in="b" dx=".5"/>
        """, units: "objectBoundingBox")
        guard chain.count == 6, case .offset(let first) = chain[0],
              case .blur(4, 6) = chain[1], case .offset(let delta) = chain[2],
              case .colorMatrix(let blue) = chain[3], case .blend(0, "normal") = chain[4],
              case .offset(let last) = chain[5] else { return XCTFail("named shadow result") }
        XCTAssertEqual(first, Point2D(x: 0, y: 5))
        XCTAssertEqual(delta, Point2D(x: -10, y: 4))
        XCTAssertEqual(last, Point2D(x: 20, y: 0))
        XCTAssertEqual(blue[14], 1)
        XCTAssertEqual(blue[18], 0.5)
        let mixed = try make("<feDropShadow dx='10%' dy='-4' stdDeviation='0'/>")
        guard mixed.count == 4, case .offset(let p) = mixed[1] else { return XCTFail("offset fallback") }
        XCTAssertEqual(p, Point2D(x: 2, y: -4))
        for invalid in ["-1", "1 -2", "1 2 3"] {
            let steps = try make("<feDropShadow stdDeviation='\(invalid)'/>")
            XCTAssertEqual(steps.count, 4)
            XCTAssertFalse(steps.contains { if case .blur = $0 { return true }; return false })
        }
    }

    func testSVGShadowExpansionSharesFilterBudget() throws {
        let shadows = String(repeating: "<feDropShadow/>", count: 15)
        func make(_ suffix: String) throws -> SVGScene {
            try scene("""
            <filter id="f">\(shadows)</filter>
            <rect width="10" height="10" filter="url(#f) \(suffix)"/>
            """)
        }
        // One initial source alias, then four steps per shadow.
        _ = try make("invert() opacity(.5) grayscale()")
        XCTAssertThrowsError(try make("invert() opacity(.5) grayscale() sepia()")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected expanded step limit") }
        }
    }
}

extension EffectTests {
    func testCompositeInputsAndBudget() throws {
        func make(_ body: String, suffix: String = "") throws -> SVGScene {
            try scene("""
            <filter id="f">\(body)</filter>
            <rect width="20" height="20" filter="url(#f) \(suffix)"/>
            """)
        }
        for input in ["in", "in2"] {
            let group = try XCTUnwrap(groups(make("<feComposite \(input)='future'/><feFlood result='future'/>")).first)
            XCTAssertEqual(group.filterOptions.composites[1]?.source, 0)
            guard case .blend(0, "over") = group.filters[1] else { return XCTFail("wrong implicit backdrop") }
        }
        for value in ["NaN", "1e90", "bad"] {
            XCTAssertThrowsError(try make("<feComposite operator='arithmetic' k1='\(value)'/>"))
        }
        let chain = String(repeating: "<feComposite/>", count: 63)
        _ = try make(chain, suffix: "opacity(.5)")
        XCTAssertThrowsError(try make(chain, suffix: "opacity(.5) invert()")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected shared primitive limit") }
        }
    }
}

extension EffectTests {
    func testComponentTransferLimits() throws {
        func make(_ functions: String) throws -> SVGScene {
            try scene("""
            <filter id="f"><feComponentTransfer>\(functions)</feComponentTransfer></filter>
            <rect width="10" height="10" filter="url(#f)"/>
            """)
        }
        let table = String(repeating: "0 ", count: 500)
        let pair = """
        <feFuncR type="table" tableValues="\(table)"/>
        <feFuncB type="discrete" tableValues="\(table)"/>
        """
        _ = try make(pair)
        XCTAssertThrowsError(try make(pair + "<feFuncA type='table' tableValues='1'/>")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected combined table limit") }
        }
        // A later declaration replaces the entire function for that channel.
        _ = try make(pair + "<feFuncR type='identity'/><feFuncA type='table' tableValues='1'/>")
    }
}

extension EffectTests {
    func testMorphologyUnitsAndInvalidRadius() throws {
        func make(_ radius: String) throws -> [SVGFilter] {
            let s = try scene("""
            <filter id="f" primitiveUnits="objectBoundingBox">
              <feMorphology radius="\(radius)" result="edge"/>
              <feOffset in="edge" dx=".1"/>
            </filter>
            <rect x="20" y="10" width="80" height="20" filter="url(#f)"/>
            """)
            return try XCTUnwrap(groups(s).first).filters
        }
        let steps = try make(".1 .25")
        guard steps.count == 2, case .blur(8, 5) = steps[0], case .offset(let delta) = steps[1] else {
            return XCTFail("expected independently scaled radii and a named result")
        }
        XCTAssertEqual(delta.x, 8)
        for bad in ["", "-1", "2 -1", "2 3 4", "2px"] {
            guard case .blur(0, 0) = try make(bad).first else { return XCTFail("invalid radius \(bad)") }
        }
    }
}

extension EffectTests {
    func testMergeReferencesAndBudget() throws {
        func make(_ nodes: String, suffix: String = "") throws -> SVGScene {
            try scene("""
            <filter id="f"><feMerge>\(nodes)</feMerge><feOffset result="later"/></filter>
            <rect width="10" height="10" filter="url(#f) \(suffix)"/>
            """)
        }
        for name in ["later", "missing"] {
            let group = try XCTUnwrap(groups(make("<feMergeNode in='\(name)'/>")).first)
            XCTAssertEqual(group.filterOptions.references, [1: 0])
        }
        XCTAssertThrowsError(try make("<feFlood/>"))
        let nodes = String(repeating: "<feMergeNode/>", count: 62)
        _ = try make(nodes, suffix: "opacity(.5)")
        XCTAssertThrowsError(try make(nodes, suffix: "opacity(.5) invert()")) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("expected shared merge node budget") }
        }
        let separate = try scene("""
        <filter id="a"><feOffset result="saved"/></filter>
        <filter id="b"><feMerge><feMergeNode in="saved"/></feMerge></filter>
        <rect width="10" height="10" filter="url(#a) url(#b)"/>
        """)
        XCTAssertEqual(groups(separate).first?.filterOptions.references, [1: 0])
    }
}

extension EffectTests {
    func testMissingLocalFilterUsesDocumentVersionAndKeepsHitGeometry() throws {
        func render(_ version: String, _ filter: String) throws -> SVGScene {
            let xml = """
            <svg \(version) width="32" height="16">
              <rect id="ink" width="32" height="16" filter="\(filter)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "host.svg", limits: SVGLimits()).scene()
        }
        let legacy = "version='1.1'"
        let empty = try render(legacy, "url('#absent')")
        XCTAssertFalse(empty.commands.contains { if case .path = $0 { true } else { false } })
        XCTAssertEqual(empty.hitTest(.init(x: 4, y: 4))?.instance.node, "ink")
        for (version, filter) in [("", "url(#absent)"), ("version='2.0'", "url(#absent)"),
                                  (legacy, "url(#absent) blur(1px)"), (legacy, "blur(1px) url(#absent)")] {
            let visible = try render(version, filter)
            XCTAssertTrue(visible.commands.contains { if case .path = $0 { true } else { false } })
        }
        XCTAssertThrowsError(try render(legacy, "url(https://example.org/f.svg#f)"))
    }
}

extension EffectTests {
    func testExternalPatternOwnershipAndGeometry() throws {
        let host = ##"""
        <svg width="64" height="32">
          <pattern id="base" width=".5" height=".25" patternContentUnits="objectBoundingBox">
            <rect width=".25" height=".25" fill="blue"/>
          </pattern>
          <pattern id="ink" href="#base"/>
          <use href="outer.svg#forward" fill="url(#ink)" stroke="url(#ink)" stroke-width="2"/>
        </svg>
        """##
        let outer = "<svg><use id='forward' href='inner.svg#pair'/></svg>"
        let inner = ##"""
        <svg>
          <pattern id="ink" width="3" height="4" patternUnits="userSpaceOnUse">
            <rect width="3" height="4" fill="red"/>
          </pattern>
          <g id="pair">
            <rect x="2" y="3" width="12" height="8" stroke="none"/>
            <rect x="20" y="5" width="24" height="12" fill="url(#ink)"/>
          </g>
        </svg>
        """##
        func build(bytes: Int) throws -> SVGScene {
            let doc = try SVGDocument(data: Data(host.utf8), source: "host.svg", limits: SVGLimits(surfaceBytes: bytes))
            return try doc.scene(resources: [
                "outer.svg": SVGResource(bytes: Data(outer.utf8), revision: "1"),
                "inner.svg": SVGResource(bytes: Data(inner.utf8), revision: "1")
            ])
        }
        let drawing = try build(bytes: 1 << 20)
        var keys = Set<SVGInstance>()
        var maps = [Affine2D]()
        for command in drawing.commands {
            guard case .pattern(_, _, let key, let tile, let map) = command else { continue }
            XCTAssertTrue(keys.insert(key).inserted)
            XCTAssertNotNil(drawing.definitions[key])
            if key.source == "host.svg" {
                XCTAssertEqual(tile.size, Size2D(width: 0.5, height: 0.25))
                maps.append(map)
            } else {
                XCTAssertEqual(key.source, "inner.svg")
                XCTAssertEqual(tile.size, Size2D(width: 3, height: 4))
                XCTAssertEqual(map, Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
            }
        }
        XCTAssertEqual(keys.count, 3)
        XCTAssertEqual(maps, [Affine2D(a: 12, b: 0, c: 0, d: 8, tx: 2, ty: 3),
                              Affine2D(a: 24, b: 0, c: 0, d: 12, tx: 20, ty: 5)])
        XCTAssertThrowsError(try build(bytes: 0)) { error in
            guard case SVGError.limitExceeded = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }
}

extension EffectTests {
    func testNonScalingMarkerFrameAndReferencePoint() throws {
        let drawing = try scene("""
        <marker id="m" markerWidth="6" markerHeight="4" viewBox="0 0 12 8" refX="4" refY="2" orient="auto">
          <rect width="12" height="8"/>
        </marker>
        <g stroke-width="4" stroke="blue" fill="none">
          <path transform="matrix(-2 0 1 3 120 10)" d="M10 10L20 20" vector-effect="non-scaling-stroke" marker-start="url(#m)"/>
          <path transform="matrix(2 0 1 1 0 0)" d="M0 10H10V20" vector-effect="non-scaling-stroke" marker-mid="url(#m)"/>
        </g>
        """)
        let placements = drawing.commands.compactMap { command -> Affine2D? in
            guard case .push(let key, let transform) = command, key.node == "marker-placement" else { return nil }
            return transform
        }
        XCTAssertEqual(placements.count, 2)
        let first = try XCTUnwrap(placements.first)
        // The mirrored diagonal points along (-1,3). Its reflected normal is (3,1).
        let unit = 4 / sqrt(10.0)
        XCTAssertEqual(-2 * first.a + first.b, -unit, accuracy: 1e-12)
        XCTAssertEqual(3 * first.b, 3 * unit, accuracy: 1e-12)
        XCTAssertEqual(-2 * first.c + first.d, 3 * unit, accuracy: 1e-12)
        XCTAssertEqual(3 * first.d, unit, accuracy: 1e-12)
        // The viewBox maps (4,2) to (2,1), which must coincide with the host vertex.
        for placement in placements {
            XCTAssertEqual(2 * placement.a + placement.c + placement.tx, 10, accuracy: 1e-12)
            XCTAssertEqual(2 * placement.b + placement.d + placement.ty, 10, accuracy: 1e-12)
        }
        let mid = try XCTUnwrap(placements.last)
        // The shear maps the two tangents to 0 and 45 degrees.
        XCTAssertEqual(2 * mid.a + mid.b, 4 * cos(Double.pi / 8), accuracy: 1e-12)
        XCTAssertEqual(mid.b, 4 * sin(Double.pi / 8), accuracy: 1e-12)
    }
}

extension EffectTests {
    func testClosedMarkerDirectionsAndCoincidentOpenEndpoints() throws {
        let result = try scene("""
        <marker id="m" orient="auto"><rect width="2" height="1"/></marker>
        <g marker-start="url(#m)" marker-end="url(#m)" fill="none">
          <path d="M10 10v10z"/>
          <path d="M30 10h-10z"/>
          <path d="M30 30v-10z"/>
          <path d="M10 30h10z"/>
          <path d="M50 10v10V10"/>
        </g>
        """)
        let maps = result.commands.compactMap { command -> Affine2D? in
            guard case .push(let key, let transform) = command, key.node == "marker-placement" else { return nil }
            return transform
        }
        // The four closed returns use the same turn convention. The open segment pair
        // keeps opposite end tangents even though both points coincide.
        let expected: [(Double, Double)] = [
            (-1, 0), (-1, 0), (0, -1), (0, -1), (1, 0), (1, 0), (0, 1), (0, 1), (0, 1), (0, -1)
        ]
        XCTAssertEqual(maps.count, expected.count)
        for (map, direction) in zip(maps, expected) {
            XCTAssertEqual(map.a, direction.0, accuracy: 1e-12)
            XCTAssertEqual(map.b, direction.1, accuracy: 1e-12)
        }
    }
}
