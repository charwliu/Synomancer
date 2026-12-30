import CSS
import Foundation
import GraphicsCore
@_spi(Testing) import SVG
import XCTest

@MainActor
final class GradientTests: XCTestCase {
    private func scene(_ body: String, visits: Int = 100_000) throws -> SVGScene {
        let xml = "<svg width='200' height='100'>\(body)</svg>"
        return try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits(visits: visits)).scene()
    }

    private func paints(_ scene: SVGScene) -> [Paint] {
        scene.commands.compactMap {
            if case .path(_, let paint, _) = $0 { return paint }
            return nil
        }
    }

    func testDefinitionCascadeAndInstanceBinding() throws {
        let result = try scene("""
        <style>
          defs { --ink: red; color: var(--ink) }
          linearGradient > stop.hot { stop-color:currentColor !important; stop-opacity:50% }
          rect { fill:url('#derived'); fill-opacity: .4 }
        </style>
        <defs>
          <linearGradient id="base" x2="75%" spreadMethod="reflect" gradientTransform="translate(.25 .5)">
            <stop class="hot" offset="30%" style="stop-color:green"/>
            <stop offset="10%" stop-color="blue"/><stop offset="120%" stop-color="white"/>
          </linearGradient>
          <linearGradient id="derived" href="#base" y2="50%" color-interpolation="linearRGB"/>
        </defs>
        <g color="black"><rect x="10" y="5" width="80" height="20" fill="yellow"/>
          <rect x="100" width="40" height="40"/></g>
        """)
        let list = paints(result)
        XCTAssertEqual(list.count, 2)
        guard case .gradient(let g) = list.first?.fill, case let .linear(start, end) = g.geometry,
              case .gradient(let last) = list.last?.fill else { return XCTFail("linear") }
        XCTAssertEqual(g.interpolation, .linearSRGB)
        XCTAssertEqual(g.spread, .reflect)
        let stops = g.stops, map = g.toUser, second = last.toUser
        XCTAssertEqual(start, Point2D(x: 0, y: 0))
        XCTAssertEqual(end, Point2D(x: 0.75, y: 0.5))
        XCTAssertEqual(map, Affine2D(a: 80, b: 0, c: 0, d: 20, tx: 30, ty: 15))
        XCTAssertEqual(second, Affine2D(a: 40, b: 0, c: 0, d: 40, tx: 110, ty: 20))
        XCTAssertEqual(stops.map(\.offset), [0.3, 0.3, 1])
        XCTAssertEqual(stops.first?.color.channels, SIMD4(1, 0, 0, 0.2))
        XCTAssertEqual(stops.last?.color.channels, SIMD4(1, 1, 1, 0.4))
    }

    func testRadialViewportAndStrokeOrder() throws {
        let result = try scene("""
        <radialGradient id="base" gradientUnits="userSpaceOnUse" spreadMethod="repeat" cx="25%" fx="10%" fr="10%">
          <stop stop-color="green"/>
        </radialGradient>
        <radialGradient id="g" xmlns:xlink="http://www.w3.org/1999/xlink" xlink:href="#base">
          <stop/><stop offset="1" stop-color="red"/>
        </radialGradient>
        <rect width="10" height="10" stroke="url(#g)" stroke-opacity="25%" paint-order="markers stroke" opacity=".5"/>
        """)
        let list = paints(result)
        XCTAssertEqual(list.count, 2)
        guard case .gradient(let g) = list.first?.stroke,
              case let .radial(center, r, focus, fr) = g.geometry else { return XCTFail("radial") }
        XCTAssertEqual(g.interpolation, .sRGB)
        XCTAssertEqual(g.spread, .repeatPattern)
        let stops = g.stops, map = g.toUser
        XCTAssertEqual(center, Point2D(x: 50, y: 50))
        XCTAssertEqual(focus, Point2D(x: 20, y: 50))
        XCTAssertEqual(r, sqrt(25000.0) / 2, accuracy: 1e-9)
        XCTAssertEqual(fr, sqrt(25000.0) / 10, accuracy: 1e-9)
        XCTAssertEqual(map, Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
        XCTAssertEqual(stops.last?.color.channels, SIMD4(1, 0, 0, 0.25))
        XCTAssertNil(list.first?.fill)
        XCTAssertNil(list.last?.stroke)
        XCTAssertNotNil(result.hitTest(Point2D(x: 5, y: 5)))
    }

    func testCSSGradientAndURLFallback() throws {
        let list = paints(try scene("""
        <rect width="100" height="20" style="color:blue;fill:linear-gradient(to right,currentColor,red)"
              stroke="url(#missing) currentColor"/>
        <rect width="10" height="10" fill="url(#missing) none" opacity=".5"/>
        """))
        XCTAssertEqual(list.count, 1)
        guard case .gradient(let g) = list.first?.fill, case let .linear(start, end) = g.geometry,
              case .color(let fallback) = list.first?.stroke else { return XCTFail("CSS gradient") }
        XCTAssertEqual(end.x - start.x, 100, accuracy: 1e-9)
        XCTAssertEqual(g.stops.first?.color.channels, SIMD4(0, 0, 1, 1))
        XCTAssertEqual(fallback.channels, SIMD4(0, 0, 1, 1))
    }

    func testSymbolUseViewportAndHit() throws {
        let result = try scene("""
        <symbol id="tile" viewBox="0 0 10 10"><rect width="100%" height="100%" fill="currentColor"/></symbol>
        <use href="#tile" width="20" height="20" color="red"/>
        <use href="#tile" x="50" width="40" height="40" color="blue"/>
        """)
        let list = paints(result)
        XCTAssertEqual(list.count, 2)
        guard case .color(let a) = list.first?.fill, case .color(let b) = list.last?.fill else { return XCTFail() }
        XCTAssertEqual(a.channels, SIMD4(1, 0, 0, 1))
        XCTAssertEqual(b.channels, SIMD4(0, 0, 1, 1))
        XCTAssertNil(result.hitTest(Point2D(x: 21, y: 10)))
        XCTAssertNotNil(result.hitTest(Point2D(x: 89, y: 39)))
    }

    func testUseDimensionsOverrideDefinitionPerAxis() throws {
        let result = try scene("""
        <symbol id="tile" width="10" height="20"><rect width="100%" height="100%"/></symbol>
        <use href="#tile" style="width: 25%"/>
        <use href="#tile" x="60" height="30"/>
        <use href="#tile" x="100" width="0"/>
        """)
        XCTAssertEqual(paints(result).count, 2)
        XCTAssertNotNil(result.hitTest(Point2D(x: 49, y: 19)))
        XCTAssertNil(result.hitTest(Point2D(x: 49, y: 21)))
        XCTAssertNotNil(result.hitTest(Point2D(x: 69, y: 29)))
        XCTAssertNil(result.hitTest(Point2D(x: 71, y: 29)))
    }

    func testDegenerateServersAndBudgets() throws {
        let path = "<rect width='5' height='5' fill='url(#a) red'/>"
        let defs = "<linearGradient id='a' x2='0'><stop/><stop stop-color='blue'/></linearGradient>"
        guard case .color(let value) = paints(try scene(defs + path)).first?.fill else { return XCTFail() }
        XCTAssertEqual(value.channels, SIMD4(0, 0, 1, 1))
        XCTAssertTrue(paints(try scene("<linearGradient id='a'/>" + path)).isEmpty)
        XCTAssertThrowsError(try scene(defs + path, visits: 5)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try scene("<linearGradient id='a' href='remote.svg#b'/>" + path)) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
        guard case .color(let fallback) = paints(try scene("<pattern id='a'/>" + path)).first?.fill else {
            return XCTFail("Empty pattern should use the fallback color")
        }
        XCTAssertEqual(fallback.channels, SIMD4(1, 0, 0, 1))
    }

    func testGradientTemplateRecoveryPreservesEachEntry() throws {
        let list = paints(try scene("""
        <defs>
          <linearGradient id="a" href="#b" x2="75%" spreadMethod="reflect"/>
          <linearGradient id="b" href="#a" x2="50%" spreadMethod="repeat">
            <stop stop-color="red"/><stop offset="1" stop-color="blue"/>
          </linearGradient>
          <radialGradient id="empty" href="#empty"/>
          <rect id="wrong" spreadMethod="repeat"><stop stop-color="red"/></rect>
          <linearGradient id="local" href="#wrong">
            <stop stop-color="green"/><stop offset="1" stop-color="blue"/>
          </linearGradient>
          <linearGradient id="missing" href="#absent"><stop stop-color="lime"/></linearGradient>
          <linearGradient id="wrong-empty" href="#wrong"/>
        </defs>
        <rect width="10" height="10" fill="url(#a)"/>
        <rect width="10" height="10" fill="url(#b)"/>
        <rect width="10" height="10" fill="url(#empty)"/>
        <rect width="10" height="10" fill="url(#local)"/>
        <rect width="10" height="10" fill="url(#missing)"/>
        <rect width="10" height="10" fill="url(#wrong-empty)"/>
        """))
        XCTAssertEqual(list.count, 4)
        guard list.count == 4, case .gradient(let a) = list[0].fill,
              case .gradient(let b) = list[1].fill, case .gradient(let local) = list[2].fill,
              case .color(let missing) = list[3].fill,
              case .linear(let aStart, let aEnd) = a.geometry,
              case .linear(let bStart, let bEnd) = b.geometry else { return XCTFail() }
        XCTAssertEqual(aStart, Point2D(x: 0, y: 0))
        XCTAssertEqual(bStart, aStart)
        XCTAssertEqual(aEnd, Point2D(x: 0.75, y: 0))
        XCTAssertEqual(bEnd, Point2D(x: 0.5, y: 0))
        XCTAssertEqual(a.spread, .reflect)
        XCTAssertEqual(b.spread, .repeatPattern)
        XCTAssertEqual(a.stops.map(\.offset), [0, 1])
        XCTAssertEqual(a.stops.map(\.color.channels), [SIMD4(1, 0, 0, 1), SIMD4(0, 0, 1, 1)])
        XCTAssertEqual(b.stops.map(\.offset), a.stops.map(\.offset))
        XCTAssertEqual(b.stops.map(\.color.channels), a.stops.map(\.color.channels))
        XCTAssertEqual(local.spread, .pad)
        XCTAssertEqual(local.stops.count, 2)
        XCTAssertEqual(missing.channels, SIMD4(0, 1, 0, 1))
    }

    func testInvalidGradientParametersStayLocalToTheBrush() throws {
        let list = paints(try scene("""
        <defs>
          <linearGradient id="recover" gradientUnits="bogus" spreadMethod="bogus" gradientTransform="invalid()">
            <stop offset="5mm" stop-color="red"/><stop offset="50%"/><stop offset="-1mm"/>
            <stop offset="200%" stop-color="blue"/>
          </linearGradient>
          <linearGradient id="singular" gradientTransform="matrix(1 1 1 1 3 4)"><stop/><stop offset="1"/></linearGradient>
          <radialGradient id="negative-r" r="-20%"><stop/><stop offset="1"/></radialGradient>
          <radialGradient id="negative-fr" fr="-2"><stop/><stop offset="1"/></radialGradient>
        </defs>
        <rect x="10" width="20" height="10" fill="url(#recover)"/>
        <rect width="10" height="10" fill="url(#singular)" stroke="blue"/>
        <rect width="10" height="10" fill="url(#negative-r)"/>
        <rect width="10" height="10" fill="url(#negative-fr)"/>
        <rect width="10" height="10" fill="lime"/>
        """))
        XCTAssertEqual(list.count, 4)
        guard list.count == 4, case .gradient(let recovered) = list[0].fill,
              case .color(let stroke) = list[1].stroke, case .gradient(let radial) = list[2].fill,
              case .radial(_, _, _, let fr) = radial.geometry,
              case .color(let neighbor) = list[3].fill else { return XCTFail() }
        XCTAssertEqual(fr, 0)
        XCTAssertEqual(recovered.spread, .pad)
        XCTAssertEqual(recovered.toUser, Affine2D(a: 20, b: 0, c: 0, d: 10, tx: 10, ty: 0))
        XCTAssertEqual(recovered.stops.map(\.offset), [0, 0.5, 0.5, 1])
        XCTAssertNil(list[1].fill)
        XCTAssertEqual(stroke.channels, SIMD4(0, 0, 1, 1))
        XCTAssertEqual(neighbor.channels, SIMD4(0, 1, 0, 1))
    }
}

extension GradientTests {
    func testImportedStylesAndViewportRebuild() throws {
        let xml = """
        <svg><style>@import '../css/main.css'</style>
        <linearGradient id="ink" gradientUnits="userSpaceOnUse"><stop/><stop offset="1"/></linearGradient>
        <rect width="100%" height="10" fill="url(#ink)"/></svg>
        """
        let document = try SVGDocument(data: Data(xml.utf8), source: "img/a.svg", limits: SVGLimits())
        func resource(_ css: String) -> SVGResource { SVGResource(bytes: Data(css.utf8), revision: "1") }
        let resources = ["css/main.css": resource("@import './sub/colors.css'"),
                         "css/sub/colors.css": resource("stop { stop-color:red } @media (min-width:200px) { stop { stop-color:blue } }")]
        XCTAssertThrowsError(try document.scene())
        XCTAssertThrowsError(try document.scene(resources: ["css/main.css": resource("@import '../../outside.css'")])) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
        for width in [100.0, 240.0] {
            let result = try document.scene(viewport: Size2D(width: width, height: 60), resources: resources)
            guard case .gradient(let g) = paints(result).first?.fill, case .linear(_, let end) = g.geometry else {
                return XCTFail("paint")
            }
            XCTAssertEqual(end.x, width)
            XCTAssertEqual(g.stops.first?.color.channels, width < 200 ? SIMD4(1, 0, 0, 1) : SIMD4(0, 0, 1, 1))
        }
    }
}

extension GradientTests {
    func testExternalUseKeepsGradientOwnerAcrossNestedDocuments() throws {
        let host = ##"""
        <svg width="80" height="40">
          <linearGradient id="base"><stop stop-color="blue"/><stop offset="1" stop-color="red"/></linearGradient>
          <linearGradient id="ink" href="#base"/>
          <use href="outer.svg#group" fill="url(#ink)" stroke="url(#ink)" stroke-width="2"/>
        </svg>
        """##
        let outer = ##"""
        <svg><g id="group"><use href="inner.svg#items"/></g></svg>
        """##
        let inner = ##"""
        <svg>
          <linearGradient id="ink"><stop stop-color="lime"/><stop offset="1" stop-color="black"/></linearGradient>
          <g id="items">
            <rect x="2" y="3" width="12" height="8"/>
            <rect x="20" y="5" width="24" height="10" fill="url(#ink)"/>
          </g>
        </svg>
        """##
        let doc = try SVGDocument(data: Data(host.utf8), source: "host.svg", limits: SVGLimits())
        let list = try paints(doc.scene(resources: [
            "outer.svg": SVGResource(bytes: Data(outer.utf8), revision: "1"),
            "inner.svg": SVGResource(bytes: Data(inner.utf8), revision: "1")
        ]))
        XCTAssertEqual(list.count, 2)
        guard case .gradient(let inherited) = list.first?.fill,
              case .gradient(let local) = list.last?.fill,
              case .gradient(let stroke) = list.last?.stroke else { return XCTFail("missing gradient") }
        XCTAssertEqual(inherited.stops.first?.color.channels, SIMD4(0, 0, 1, 1))
        XCTAssertEqual(local.stops.first?.color.channels, SIMD4(0, 1, 0, 1))
        XCTAssertEqual(stroke.stops.first?.color.channels, SIMD4(0, 0, 1, 1))
        XCTAssertEqual(inherited.toUser, Affine2D(a: 12, b: 0, c: 0, d: 8, tx: 2, ty: 3))
        XCTAssertEqual(stroke.toUser, Affine2D(a: 24, b: 0, c: 0, d: 10, tx: 20, ty: 5))
    }
}

extension GradientTests {
    func testCurrentColorPaintInheritanceBySVGVersion() throws {
        func render(_ version: String) throws -> [Paint] {
            let xml = ##"""
            <svg \##(version) width="64" height="16" color="lime" fill="currentColor">
              <style>.pen { stroke: url('#missing') currentColor; color: blue }</style>
              <g class="pen">
                <rect width="12" height="12" color="red" fill="inherit"/>
                <rect x="16" width="12" height="12" color="red" fill="currentColor" stroke="currentColor"/>
              </g>
            </svg>
            """##
            let doc = try SVGDocument(data: Data(xml.utf8), source: "paint.svg", limits: SVGLimits())
            return try paints(doc.scene())
        }
        for version in ["version='1.1'", "version='2.0'", ""] {
            let items = try render(version)
            XCTAssertEqual(items.count, 2)
            guard case .color(let fill) = items.first?.fill, case .color(let stroke) = items.first?.stroke,
                  case .color(let ownFill) = items.last?.fill, case .color(let ownStroke) = items.last?.stroke
            else { return XCTFail("Missing paints for \(version)") }
            let legacy = version == "version='1.1'"
            XCTAssertEqual(fill.channels, legacy ? SIMD4(0, 1, 0, 1) : SIMD4(1, 0, 0, 1))
            XCTAssertEqual(stroke.channels, legacy ? SIMD4(0, 0, 1, 1) : SIMD4(1, 0, 0, 1))
            XCTAssertEqual(ownFill.channels, SIMD4(1, 0, 0, 1))
            XCTAssertEqual(ownStroke.channels, SIMD4(1, 0, 0, 1))
        }
    }
}

extension GradientTests {
    func testSVG11FocusAfterInheritanceBeforeMapping() throws {
        func geometry(_ version: String, _ attributes: String = "", profile: Bool = false) throws -> GraphicsCore.Gradient.Geometry {
            let xml = """
            <svg \(version) width="200" height="100">
              <radialGradient id="a" cx="0" cy=".1" r=".25" fx=".5" fy=".5"
                gradientTransform="scale(2 1)" \(attributes)>
                <stop/><stop offset="1" stop-color="red"/>
              </radialGradient>
              <radialGradient id="b" href="#a" cx=".2"/>
              <rect width="200" height="100" fill="url(#b)"/>
            </svg>
            """
            let result = try SVGDocument(data: Data(xml.utf8), source: "focus.svg", limits: SVGLimits(), defaultSVG11: profile).scene()
            guard case .gradient(let gradient) = paints(result).first?.fill else { throw SVGError.invalidDocument }
            return gradient.geometry
        }
        let legacy = "version='1.1'"
        for (version, attrs, x, y) in [("", "", 0.35, 0.30), ("version='2.0'", "", 0.5, 0.5),
                                        ("", "fr='.1'", 0.5, 0.5)] {
            guard case let .radial(_, _, f, _) = try geometry(version, attrs, profile: true) else { return XCTFail() }
            XCTAssertEqual(f.x, x, accuracy: 1e-14)
            XCTAssertEqual(f.y, y, accuracy: 1e-14)
        }
        guard case let .radial(center, radius, focus, fr) = try geometry(legacy) else { return XCTFail() }
        XCTAssertEqual(center, Point2D(x: 0.2, y: 0.1))
        XCTAssertEqual(radius, 0.25)
        XCTAssertEqual(fr, 0)
        // 3:4:5 triangle in the unit square, before either nonuniform scale.
        XCTAssertEqual(focus.x, 0.35, accuracy: 1e-14)
        XCTAssertEqual(focus.y, 0.30, accuracy: 1e-14)
        for (version, attrs, expected) in [("", "", 0.0), ("version='2.0'", "", 0), (legacy, "fr='.1'", 0.1)] {
            guard case let .radial(_, _, f, r) = try geometry(version, attrs) else { return XCTFail() }
            XCTAssertEqual(f, Point2D(x: 0.5, y: 0.5))
            XCTAssertEqual(r, expected)
        }
    }
}

extension GradientTests {
    func testNegativeFocalRadiusPreservesInheritedRadialGeometry() throws {
        let list = paints(try scene("""
        <defs>
          <radialGradient id="base" cx=".6" cy=".4" fx=".3" fy=".2" r=".5" fr=".1">
            <stop stop-color="blue"/><stop offset="1" stop-color="cyan"/>
          </radialGradient>
          <radialGradient id="negative" href="#base" fr="-25%"/>
          <radialGradient id="derived" href="#negative"/>
        </defs>
        <rect x="10" y="5" width="80" height="40" fill="url(#derived) red" stroke="url(#base)"/>
        """))
        XCTAssertEqual(list.count, 1)
        guard case .gradient(let fill) = list.first?.fill, case .gradient(let stroke) = list.first?.stroke,
              case let .radial(center, radius, focus, fr) = fill.geometry,
              case let .radial(_, _, _, baseFR) = stroke.geometry else { return XCTFail("Expected both gradients") }
        XCTAssertEqual(center, Point2D(x: 0.6, y: 0.4))
        XCTAssertEqual(radius, 0.5)
        XCTAssertEqual(focus, Point2D(x: 0.3, y: 0.2))
        XCTAssertEqual(fr, 0)
        XCTAssertEqual(baseFR, 0.1)
        XCTAssertEqual(fill.toUser, Affine2D(a: 80, b: 0, c: 0, d: 40, tx: 10, ty: 5))
    }
}

extension GradientTests {
    func testSingularTransformFallbackBelongsToConsumer() throws {
        let list = paints(try scene("""
        <defs><linearGradient id="g" gradientTransform="scale(0)"><stop/></linearGradient></defs>
        <g fill="url(#g) currentColor" fill-opacity=".8">
          <rect color="lime" width="10" height="10"/>
          <rect color="red" x="10" width="10" height="10"/>
        </g>
        """))
        guard list.count == 2, case .color(let a) = list[0].fill,
              case .color(let b) = list[1].fill else { return XCTFail("missing fallback") }
        XCTAssertEqual(a.channels, SIMD4(0, 1, 0, 0.8))
        XCTAssertEqual(b.channels, SIMD4(1, 0, 0, 0.8))
    }

    func testEmptyTransformInTemplateChain() throws {
        let list = paints(try scene("""
        <defs>
          <linearGradient id="base" gradientTransform="translate(.5 0)">
            <stop/><stop offset="1" stop-color="red"/>
          </linearGradient>
          <radialGradient id="mid" href="#base" gradientTransform=" "/>
          <linearGradient id="g" href="#mid" gradientTransform=""/>
          <linearGradient id="reset" href="#g" gradientTransform="scale(1)"/>
        </defs>
        <rect width="20" height="10" fill="url(#g)"/>
        <rect width="20" height="10" fill="url(#reset)"/>
        """))
        guard list.count == 2, case .gradient(let a) = list[0].fill,
              case .gradient(let b) = list[1].fill else { return XCTFail("missing gradient") }
        XCTAssertEqual(a.toUser, Affine2D(a: 20, b: 0, c: 0, d: 10, tx: 10, ty: 0))
        XCTAssertEqual(b.toUser, Affine2D(a: 20, b: 0, c: 0, d: 10, tx: 0, ty: 0))
    }
}

extension GradientTests {
    func testCoincidentRadialConstantPaintAfterInheritance() throws {
        let list = paints(try scene("""
        <defs>
          <radialGradient id="base" r="25%">
            <stop stop-color="cyan" stop-opacity=".5"/>
            <stop offset="1" stop-color="#00ffff" stop-opacity=".5"/>
          </radialGradient>
          <radialGradient id="equal" href="#base" fr=".25"/>
          <radialGradient id="moving" href="#equal" fx=".4"/>
          <radialGradient id="invalid" href="#equal" gradientTransform="scale(0)"/>
        </defs>
        <rect width="20" height="10" fill="url(#equal) red" fill-opacity=".5"/>
        <rect width="20" height="10" fill="url(#moving) red"/>
        <rect width="20" height="10" fill="url(#invalid) red"/>
        """))
        guard list.count == 3, case .color(let solid) = list[0].fill,
              case .gradient = list[1].fill, case .color(let fallback) = list[2].fill
        else { return XCTFail("constant, nonconcentric and invalid paints must remain distinct") }
        XCTAssertEqual(solid.channels, SIMD4(0, 1, 1, 0.25))
        XCTAssertEqual(fallback.channels, SIMD4(1, 0, 0, 1))
    }
}

extension GradientTests {
    func testExplicitUseAndSymbolViewportDimensionsBeatCSSPerAxis() throws {
        let result = try scene("""
        <style>use, symbol { width: 45px !important; height: 35px }</style>
        <defs>
          <symbol id="s" width="12" height="18"><rect width="70" height="70"/></symbol>
          <svg id="v" width="50" height="50"><rect width="70" height="70"/></svg>
        </defs>
        <use href="#s" width="20" height="10" style="height: 60px"/>
        <use href="#v" x="50" width="10%"/>
        <use href="#s" x="110" width="0"/>
        """)
        XCTAssertNotNil(result.hitTest(.init(x: 19, y: 9)))
        XCTAssertNil(result.hitTest(.init(x: 20.5, y: 9)))
        XCTAssertNil(result.hitTest(.init(x: 19, y: 10.5)))
        XCTAssertNotNil(result.hitTest(.init(x: 69, y: 34)))
        XCTAssertNil(result.hitTest(.init(x: 70.5, y: 34)))
        XCTAssertNil(result.hitTest(.init(x: 69, y: 35.5)))
        XCTAssertNil(result.hitTest(.init(x: 111, y: 1)))

        let variable = try scene("""
        <symbol id="box"><rect width="100%" height="100%"/></symbol>
        <use href="#box" style="--w: 25px" width="var(--w)" height="15"/>
        """)
        XCTAssertNotNil(variable.hitTest(.init(x: 24.5, y: 10)))
        XCTAssertNil(variable.hitTest(.init(x: 25.5, y: 10)))

        let symbol = try scene("""
        <symbol id="s" width="12" height="18" style="width: 40px; height: 40px">
          <rect width="70" height="70"/>
        </symbol>
        <use href="#s"/>
        """)
        XCTAssertNotNil(symbol.hitTest(.init(x: 11, y: 17)))
        XCTAssertNil(symbol.hitTest(.init(x: 12.5, y: 17)))
        XCTAssertNil(symbol.hitTest(.init(x: 11, y: 18.5)))
    }
}
