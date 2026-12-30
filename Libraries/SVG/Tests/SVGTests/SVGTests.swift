import CSS
import Foundation
@_spi(Rendering) import GraphicsCore
@_spi(MVG) @_spi(Testing) import SVG
import SVGHBText
import XCTest
import zlib

@MainActor
final class SVGTests: XCTestCase {
    private func document(_ xml: String, depth: Int = 96, visits: Int = 100_000) throws -> SVGDocument {
        try SVGDocument(data: Data(xml.utf8), source: "images/a.svg", limits: SVGLimits(depth: depth, visits: visits))
    }

    private func paths(_ scene: SVGScene) -> [(elements: [PathElement2D], paint: Paint)] {
        scene.commands.compactMap {
            guard case let .path(elements, paint, _) = $0 else { return nil }
            return (elements, paint)
        }
    }

    func testOversizedPNGAreaReductionAndLimits() throws {
        // Each pair of rows alternates black and white. Both 2x2 and 4x4
        // destinations average exactly 127.5, with opaque alpha.
        let side = 4104
        func word(_ value: UInt32) -> [UInt8] {
            withUnsafeBytes(of: value.bigEndian) { Array($0) }
        }
        func chunk(_ tag: String, _ payload: [UInt8]) -> [UInt8] {
            let body = Array(tag.utf8) + payload
            let checksum = crc32(0, body, UInt32(body.count))
            return word(UInt32(payload.count)) + body + word(UInt32(checksum))
        }
        var raw = [UInt8](repeating: 0, count: side * (side + 1))
        for row in stride(from: 1, to: side, by: 2) {
            let start = row * (side + 1) + 1
            raw.replaceSubrange(start..<(start + side), with: repeatElement(UInt8(255), count: side))
        }
        var size = compressBound(UInt(raw.count))
        var compressed = [UInt8](repeating: 0, count: Int(size))
        XCTAssertEqual(compress(&compressed, &size, raw, UInt(raw.count)), Z_OK)
        let axis = word(UInt32(side))
        var png: [UInt8] = [137,80,78,71,13,10,26,10]
        png += chunk("IHDR", axis + axis + [8,0,0,0,0])
        png += chunk("IDAT", Array(compressed.prefix(Int(size))))
        png += chunk("IEND", [])
        func scene(_ body: String, pixels: Int = 16777216) throws -> SVGScene {
            let xml = "<svg width='10' height='10'>\(body)</svg>"
            let doc = try SVGDocument(data: Data(xml.utf8), source: "root.svg", limits: SVGLimits(decodedPixels: pixels))
            return try doc.scene(resources: ["a.png": SVGResource(bytes: Data(png), revision: "1")],
                                 text: SVGHarfBuzzProvider())
        }
        let image = "<image width='2' height='2' href='a.png'/>"
        let images = try scene(image + "<image width='4' height='4' href='a.png'/>").resources.images.values
        XCTAssertEqual(images.map(\.width).sorted(), [2, 4])
        for resource in images {
            XCTAssertEqual(resource.bytes, Array(repeating: [UInt8(128),128,128,255],
                                                 count: resource.width * resource.height).flatMap { $0 })
        }
        XCTAssertThrowsError(try scene(image, pixels: 4))
        XCTAssertThrowsError(try scene("<image href='a.png'/>"))
        XCTAssertThrowsError(try scene("<g image-rendering='crisp-edges'>\(image)</g>"))
        png[png.count - 1] ^= 1
        XCTAssertThrowsError(try scene(image))
    }

    func testRootedPNGRequiresExplicitResourceAndPixelBudget() throws {
        let key = "/images/icon.png"
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGP4z/C/geH/fwYAFXYEfeZc/isAAAAASUVORK5CYII="
        let resources = [key: SVGResource(bytes: try XCTUnwrap(Data(base64Encoded: png)), revision: "1")]
        let xml = "<svg width='8' height='8'><image href='\(key)' width='8' height='8' style='width:min-content;height:min-content'/></svg>"
        let doc = try document(xml)
        XCTAssertTrue(doc.references.isEmpty)
        let decoder = SVGHarfBuzzProvider()
        XCTAssertThrowsError(try doc.scene(text: decoder))
        let scene = try doc.scene(resources: resources, text: decoder)
        XCTAssertEqual(scene.resources.images.values.first?.bytes, [128, 0, 128, 128, 0, 0, 0, 0])
        let limited = try SVGDocument(data: Data(xml.utf8), source: "test.svg", limits: SVGLimits(decodedPixels: 1))
        XCTAssertThrowsError(try limited.scene(resources: resources, text: decoder))
        for path in ["//other/icon.png", "/../icon.png", "/images/../icon.png", "/%2e%2e/icon.png"] {
            XCTAssertThrowsError(try document(xml.replacingOccurrences(of: key, with: path)))
        }
    }

    func testInlineMarkerIsolationAndInertUse() throws {
        func scene(_ content: String) throws -> SVGScene {
            let xml = "<svg><marker id='arrow' markerWidth='4' markerHeight='4'>\(content)</marker></svg>"
            let url = "data:image/svg+xml;base64," + Data(xml.utf8).base64EncodedString()
            return try document("""
            <svg width="24" height="16">
              <style>path { marker-start: url(\(url)#%61rrow) }</style>
              <path d="M2 2H20" fill="none"/>
            </svg>
            """).scene()
        }
        XCTAssertEqual(try paths(scene("<rect width='4' height='4'/>")).count, 1)
        for content in ["<script/>", "<image href='other.svg'/>", "<use href='other.svg#x'/>"] {
            XCTAssertThrowsError(try scene(content))
        }
        let doc = try document("""
        <svg width="20" height="10" xmlns:xlink="http://www.w3.org/1999/xlink">
          <use xlink:href=" DATA:image/svg+xml;base64,%%%#x"/>
          <rect id="sibling" width="10" height="10"/>
        </svg>
        """)
        XCTAssertTrue(doc.references.isEmpty)
        let drawing = try doc.scene()
        XCTAssertEqual(drawing.hitTest(.init(x: 5, y: 5))?.instance.node, "sibling")
        XCTAssertNil(drawing.hitTest(.init(x: 15, y: 5)))
    }

    func testExternalGradientOwnershipAndFallback() throws {
        let doc = try document("""
        <svg width="30" height="10">
          <linearGradient id="g"><stop stop-color="blue"/></linearGradient>
          <g xml:base="lib/" fill="url(colors.svg#g) red">
            <rect width="10" height="10"/>
            <rect x="10" width="10" height="10" fill="url(#g)"/>
            <rect x="20" width="10" height="10" fill="url(colors.svg#missing) red"/>
          </g>
        </svg>
        """)
        let library = """
        <svg><linearGradient id="g" href="#local"/>
          <linearGradient id="local"><stop stop-color="lime"/></linearGradient></svg>
        """
        let resource = SVGResource(bytes: Data(library.utf8), revision: "1")
        let drawing = try doc.scene(resources: ["images/lib/colors.svg": resource])
        let colors = paths(drawing).compactMap { item -> SIMD4<Double>? in
            guard case .color(let color) = item.paint.fill else { return nil }
            return color.channels
        }
        XCTAssertEqual(colors, [.init(0, 1, 0, 1), .init(0, 0, 1, 1), .init(1, 0, 0, 1)])
        XCTAssertThrowsError(try document("""
        <svg><rect width="10" height="10" fill="url(../../outside.svg#g)"/></svg>
        """).scene(resources: ["outside.svg": resource]))
    }

    func testInlineSVGViewAndURLBoundaries() throws {
        let data = "data:image/svg+xml,%3Csvg viewBox='0 0 40 20'%3E%3Cview id='half' viewBox='0 0 20 20'/%3E%3Crect width='20' height='20' fill='%23008000'/%3E%3C/svg%3E"
        let doc = try document("""
        <svg width="60" height="20">
          <image id="full" href="\(data)" height="20"/>
          <image id="half" x="40" href="\(data)#h%61lf" width="20"/>
        </svg>
        """)
        XCTAssertTrue(doc.references.isEmpty)
        let drawing = try doc.scene()
        XCTAssertEqual(paths(drawing).count, 2)
        XCTAssertEqual(drawing.hitTest(.init(x: 50, y: 18))?.instance.node, "half")
        for body in ["%ZZ", "%3Csvg%3E%3Cimage href='other.svg'/%3E%3C/svg%3E"] {
            XCTAssertThrowsError(try document("""
            <svg><image href="data:image/svg+xml,\(body)" width="10" height="10"/></svg>
            """).scene())
        }
    }

    func testInvalidTransformFallsBackWithoutRemovingSiblings() throws {
        let drawing = try document("""
        <svg width="60" height="25">
          <rect id="bad" width="10" height="10" transform="translate(30) nonsense"/>
          <rect id="valid" width="10" height="10" transform="translate(20 0)"/>
        </svg>
        """).scene()
        XCTAssertEqual(drawing.hitTest(.init(x: 5, y: 5))?.instance.node, "bad")
        XCTAssertEqual(drawing.hitTest(.init(x: 25, y: 5))?.instance.node, "valid")
        XCTAssertNil(drawing.hitTest(.init(x: 35, y: 5)))
    }

    func testSuppliedExternalUseKeepsHostPlacementAndCutsDocumentCycles() throws {
        let root = try document(##"""
        <svg width="80" height="30"><use href="b.svg#ink" x="20" fill="red"/></svg>
        """##)
        let foreign = ##"""
        <svg><g id="ink"><use href="a.svg#loop"/><rect id="rect" width="12" height="10"/></g></svg>
        """##
        let supplied = ["images/b.svg": SVGResource(bytes: Data(foreign.utf8), revision: "fixture")]
        let drawing = try root.scene(resources: supplied)
        XCTAssertEqual(root.references.map(\.reference), ["b.svg"])
        XCTAssertEqual(paths(drawing).count, 1)
        XCTAssertNil(drawing.hitTest(.init(x: 5, y: 5)))
        XCTAssertEqual(drawing.hitTest(.init(x: 24, y: 5))?.instance.node, "rect")
        guard case .color(let fill) = paths(drawing)[0].paint.fill else { return XCTFail("Expected host paint") }
        XCTAssertEqual(fill.channels, SIMD4(1, 0, 0, 1))
    }

    func testSelfReferencingSVGImagePaintsOneNestedFrame() throws {
        let drawing = try document("""
        <svg viewBox="0 0 40 40">
          <image href="a.svg" x="10" y="10" width="20" height="20"/>
          <rect width="40" height="40" fill="none" stroke="black"/>
        </svg>
        """).scene()
        XCTAssertEqual(paths(drawing).count, 2)
    }

    func testInvalidPaintDeclarationsPreserveTheCascade() throws {
        let scene = try document(##"""
        <svg width="100" height="20">
          <style>
            .keep { fill: lime; stroke: blue; opacity: 0.5; paint-order: stroke }
            .keep { fill: #qqq; stroke: bad; opacity: 1mm; paint-order: stroke stroke }
          </style>
          <rect class="keep" width="10" height="10"/>
          <g fill="red" stroke="black" stroke-width="3" stroke-dasharray="2, 1">
            <rect x="20" width="10" height="10" fill="var(--bad, #qqq)"
                  stroke-width="-4" stroke-dasharray="2, -1"/>
          </g>
          <rect x="40" width="10" height="10" fill="rgba(0, 50%, 0, 0.5)" fill-rule="bad"/>
          <rect x="60" width="10" height="10" fill="red icc-color(profile, 0, 0.5, 1)" fill-rule=" EVENODD "/>
        </svg>
        """##).scene()
        let paints = paths(scene).map(\.paint)
        XCTAssertEqual(paints.count, 5)
        guard paints.count == 5,
              case .color(let stroke) = paints[0].stroke,
              case .color(let fill) = paints[1].fill,
              case .color(let inherited) = paints[2].fill,
              case .color(let initial) = paints[3].fill,
              case .color(let legacy) = paints[4].fill else { return XCTFail() }
        XCTAssertNil(paints[0].fill)
        XCTAssertEqual(stroke.channels, .init(0, 0, 1, 1))
        XCTAssertEqual(fill.channels, .init(0, 1, 0, 1))
        XCTAssertEqual(inherited.channels, .init(1, 0, 0, 1))
        XCTAssertEqual(paints[2].style?.width, 3)
        XCTAssertEqual(paints[2].style?.dash, [2, 1])
        XCTAssertEqual(initial.channels, .init(0, 0, 0, 1))
        XCTAssertEqual(paints[3].rule, .nonZero)
        XCTAssertEqual(legacy.channels, .init(1, 0, 0, 1))
        XCTAssertEqual(paints[4].rule, .evenOdd)
    }

    func testPaintServerWrongTargetFallsBackPerLayer() throws {
        let scene = try document(##"""
        <svg width="60" height="20">
          <defs>
            <rect id="target" width="4" height="4"/>
            <linearGradient id="gradient"><stop stop-color="white"/><stop offset="1" stop-color="black"/></linearGradient>
          </defs>
          <rect width="10" height="10" fill="url(#target)" stroke="url(#target) red"/>
          <rect x="20" width="10" height="10" fill="url(#missing) lime icc-color(profile, 0, 0.5, 1)"/>
          <rect x="40" width="10" height="10" fill="url(#target)"/>
          <rect x="50" width="10" height="10" fill="url(#gradient) lime icc-color(profile, 0, 0.5, 1)"/>
        </svg>
        """##).scene()
        let paints = paths(scene).map(\.paint)
        XCTAssertEqual(paints.count, 3)
        guard paints.count == 3, case .color(let stroke) = paints[0].stroke,
              case .color(let fill) = paints[1].fill, case .gradient = paints[2].fill else { return XCTFail() }
        XCTAssertNil(paints[0].fill)
        XCTAssertEqual(stroke.channels, .init(1, 0, 0, 1))
        XCTAssertEqual(fill.channels, .init(0, 1, 0, 1))
        XCTAssertThrowsError(try document("""
        <svg width="20" height="20"><rect width="10" height="10" fill="url(external.svg) red"/></svg>
        """).scene()) { error in
            guard case SVGError.forbiddenResource = error else { return XCTFail("\(error)") }
        }
    }

    func testStrokeParameterRecoveryAndDashExpressions() throws {
        let scene = try document("""
        <svg width="50" height="30" fill="none" stroke="green">
          <path d="M0 2L12 2L10 8" stroke-linecap="miter" stroke-miterlimit="5mm" stroke-dasharray="2, -1"/>
          <path d="M0 12L12 12L10 18" stroke-linejoin="miter-clip" stroke-miterlimit="0.5"/>
          <path d="M0 22L12 22L10 28" stroke-miterlimit=" 10 " stroke-dasharray="calc(1px + 1px), 1"/>
        </svg>
        """).scene()
        let styles = paths(scene).compactMap { $0.paint.style }
        guard styles.count == 3 else { return XCTFail("Expected three recovered strokes") }
        XCTAssertEqual(styles[0].startCap, .butt)
        XCTAssertEqual(styles[0].miterLimit, 4)
        XCTAssertTrue(styles[0].dash.isEmpty)
        XCTAssertEqual(styles[1].join, .miter)
        XCTAssertEqual(styles[1].miterLimit, 1)
        guard case .miterClip(let clipLimit) = styles[1].outlineJoin else {
            return XCTFail("Expected a clipped miter join")
        }
        XCTAssertEqual(clipLimit, 0.5)
        XCTAssertEqual(styles[2].miterLimit, 10)
        XCTAssertEqual(styles[2].dash, [2, 1])
    }

    func testMetricStrokeScene() throws {
        let drawing = try document("""
        <svg width="80" height="64" font-size="16" stroke="red">
          <g stroke-width="1ex">
            <path d="M0 8H80" font-size="24"/>
          </g>
          <path d="M0 24H80" style="stroke-width:1ch"/>
          <path d="M0 40H80" stroke-width="calc(0.5ex + 0.25em)"/>
          <path d="M0 56H80" stroke-width="8" style="stroke-width:-1ex"/>
        </svg>
        """).scene()
        XCTAssertEqual(paths(drawing).map { $0.paint.style?.width }, [8, 8, 8, 8])
    }

    func testStrokeWidthInNestedViewport() throws {
        let drawing = try document("""
        <svg width="200" height="100" stroke="red" font-size="10">
          <svg width="100" height="100" viewBox="0 0 50 50">
            <g font-size="12" stroke-width="calc(0.5em + 2vw)" stroke-dasharray="1em 10%">
              <path d="M0 10H50" font-size="20"/>
            </g>
            <path d="M0 20H50" writing-mode="vertical-rl" stroke-width="3vb"/>
            <path d="M0 30H50" stroke-width="8%"/>
            <path d="M0 40H50"/>
          </svg>
        </svg>
        """).scene()
        let pens = paths(drawing).compactMap { $0.paint.style }
        XCTAssertEqual(pens.map { $0.width }, [10, 6, 4, 1])
        XCTAssertEqual(pens.first?.dash, [12, 5])
    }

    func testDashUnitsInNestedViewport() throws {
        let drawing = try document("""
        <svg width="200" height="100" stroke="red" font-size="10">
          <svg width="100" height="100" viewBox="0 0 50 50">
            <g font-size="12" stroke-dasharray="calc(0.5em + 2vw) 10%" stroke-dashoffset="-1vh">
              <path d="M0 10H50" font-size="20"/>
            </g>
            <path d="M0 30H50" writing-mode="vertical-rl" stroke-dasharray="10vi 2.5vb" stroke-dashoffset="1vb"/>
          </svg>
        </svg>
        """).scene()
        let strokes = paths(drawing)
        XCTAssertEqual(strokes.count, 2)
        let first = try XCTUnwrap(strokes.first?.paint.style)
        let last = try XCTUnwrap(strokes.last?.paint.style)
        XCTAssertEqual(first.dash, [10, 5])
        XCTAssertEqual(first.phase, 14)
        XCTAssertEqual(last.dash, [10, 5])
        XCTAssertEqual(last.phase, 2)
    }

    func testCircleAndEllipseStrokeUseSVGStartPointAndDeclaredDashFont() throws {
        let drawing = try document("""
        <svg width="200" height="100" fill="none" stroke="green" font-size="10">
          <g font-size="20" stroke-dasharray="2em 10%" stroke-dashoffset="-0.5em">
            <circle cx="50" cy="35" r="20" font-size="40"/>
            <ellipse cx="125" cy="35" rx="30" ry="15" font-size="40" stroke-dashoffset="0.25em"/>
          </g>
        </svg>
        """).scene()
        let strokes = paths(drawing)
        XCTAssertEqual(strokes.count, 2)
        XCTAssertEqual(strokes.first?.elements.first, .move(Point2D(x: 70, y: 35)))
        XCTAssertEqual(strokes.last?.elements.first, .move(Point2D(x: 155, y: 35)))
        let diagonal = hypot(200.0, 100.0) / sqrt(2.0)
        for item in strokes {
            let dash = try XCTUnwrap(item.paint.style?.dash)
            guard dash.count == 2 else { return XCTFail("Expected a dash and a percentage gap") }
            XCTAssertEqual(dash[0], 40, accuracy: 1e-8)
            XCTAssertEqual(dash[1], diagonal * 0.1, accuracy: 1e-8)
        }
        XCTAssertEqual(try XCTUnwrap(strokes.first?.paint.style?.phase), 30 + diagonal * 0.1, accuracy: 1e-8)
        XCTAssertEqual(strokes.last?.paint.style?.phase, 10)
    }

    func testSwitchSelectsFirstEligibleChildBeforeDisplay() throws {
        let doc = try document("""
        <svg width="120" height="50" xmlns="http://www.w3.org/2000/svg" xmlns:f="urn:foreign">
          <style>#hidden { display: none }</style>
          <switch transform="translate(10 0)" fill="lime">
            <title>Group label</title>
            <f:rect width="100" height="50"/>
            <random><rect width="100" height="50"/></random>
            <image href="missing.png" requiredExtensions="urn:unsupported" width="10" height="10"/>
            <rect width="10" height="10" requiredFeatures="http://www.w3.org/TR/SVG11/feature#Animation"/>
            <rect width="10" height="10" requiredFeatures="http://www.w3.org/TR/SVG11/feature#Shape http://www.w3.org/TR/SVG11/feature#CoreAttribute"/>
            <rect width="10" height="10" systemLanguage="en-*"/>
            <rect id="preferred" width="10" height="10" aria-label="Preferred" systemLanguage="is, EN-gb, he"
                  requiredFeatures="http://www.w3.org/TR/SVG11/feature#Structure http://www.w3.org/TR/SVG11/feature#Shape"/>
            <rect id="fallback" x="20" width="10" height="10" aria-label="Fallback"/>
          </switch>
          <switch>
            <rect id="hidden" x="50" width="10" height="10"/>
            <rect x="60" width="10" height="10"/>
          </switch>
          <switch>
            <rect x="70" width="10" height="10" visibility="hidden"/>
            <rect x="80" width="10" height="10"/>
          </switch>
          <g requiredExtensions=""><rect x="90" width="10" height="10"/></g>
          <rect x="100" width="10" height="10" systemLanguage=""/>
        </svg>
        """)
        let matching = [["en"], ["EN_gb"], ["en-US", "is"], ["iw"]]
        for languages in matching + [["en-US"], ["eng"], []] {
            let scene = try doc.scene(preferredLanguages: languages)
            let preferred = matching.contains(languages)
            XCTAssertEqual(scene.hitTest(.init(x: 15, y: 5))?.instance.node, preferred ? "preferred" : nil)
            XCTAssertEqual(scene.hitTest(.init(x: 35, y: 5))?.instance.node, preferred ? nil : "fallback")
            XCTAssertEqual(scene.accessibility.map(\.label), [preferred ? "Preferred" : "Fallback"])
            let drawings = paths(scene)
            XCTAssertEqual(drawings.count, 1)
            guard case .color(let color) = drawings.first?.paint.fill else { return XCTFail() }
            XCTAssertEqual(color.channels, .init(0, 1, 0, 1))
        }
    }

    func testSwitchDoesNotContributeClipGeometry() throws {
        let doc = try document(##"""
        <svg width="40" height="20">
          <clipPath id="clip" systemLanguage="ru">
            <switch><rect width="10" height="10"/></switch>
            <rect x="20" width="10" height="10"/>
          </clipPath>
          <rect width="40" height="20" clip-path="url(#clip)"/>
        </svg>
        """##)
        let scene = try doc.scene(preferredLanguages: ["en"])
        XCTAssertNil(scene.hitTest(.init(x: 5, y: 5)))
        XCTAssertNotNil(scene.hitTest(.init(x: 25, y: 5)))
    }

    func testNestedViewportClipAndVisibleOverflow() throws {
        let scene = try document("""
            <svg width="160" height="80">
              <svg x="10" y="25" width="60" height="20" viewBox="0 0 10 10" preserveAspectRatio="xMidYMid slice">
                <rect width="10" height="10"/>
              </svg>
              <svg x="90" y="25" width="60" height="20" viewBox="0 0 10 10" preserveAspectRatio="xMidYMid slice"
                   overflow="visible"><rect width="10" height="10"/></svg>
            </svg>
            """).scene()
        XCTAssertNil(scene.hitTest(.init(x: 40, y: 15)))
        XCTAssertNotNil(scene.hitTest(.init(x: 40, y: 30)))
        XCTAssertNotNil(scene.hitTest(.init(x: 120, y: 15)))
    }

    func testStandaloneCSSAndViewport() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Shapes", withExtension: "svg", subdirectory: "Fixtures"))
        let doc = try SVGDocument(data: Data(contentsOf: url), source: "Shapes.svg", limits: SVGLimits())
        XCTAssertEqual(doc.intrinsicSize, Size2D(width: 200, height: 100))
        let scene = try doc.scene()
        let shape = try XCTUnwrap(paths(scene).first)
        guard case .color(let fill) = shape.paint.fill, case .color(let stroke) = shape.paint.stroke else { return XCTFail() }
        XCTAssertEqual(fill.channels, .init(0.2, 0.4, 0.6, 1))
        XCTAssertEqual(stroke.channels, .init(1, 0, 0, 1))
        XCTAssertEqual(shape.paint.style?.width, 2)
        XCTAssertEqual(scene.accessibility.first?.label, "Box")
        XCTAssertEqual(scene.accessibility.first?.bounds, Rect2D(origin: .init(x: 10, y: 2), size: .init(width: 100, height: 40)))
        XCTAssertEqual(scene.hitTest(.init(x: 12, y: 5))?.link, "chapter.xhtml#start")
        let tall = try doc.scene(viewport: .init(width: 200, height: 200))
        XCTAssertNil(tall.hitTest(.init(x: 12, y: 5)))
        XCTAssertEqual(tall.hitTest(.init(x: 12, y: 55))?.instance.node, "first")
    }

    func testUseAndNamespaces() throws {
        let doc = try document(##"""
        <svg xmlns:l="http://www.w3.org/1999/xlink">
          <defs><path id="p" d="M0 0h10v10h-10z"/></defs>
          <use l:href="#p" x="5" fill="red"/><use href="#p" x="10" fill="blue"/>
        </svg>
        """##)
        let scene = try doc.scene()
        XCTAssertEqual(scene.bounds.size, Size2D(width: 300, height: 150))
        let first = try XCTUnwrap(scene.hitTest(.init(x: 6, y: 5)))
        let last = try XCTUnwrap(scene.hitTest(.init(x: 11, y: 5)))
        XCTAssertNotEqual(first.instance.useChain, last.instance.useChain)
        XCTAssertEqual(first.instance.node, last.instance.node)
        let paints = paths(scene).compactMap { path -> SIMD4<Double>? in
            if case .color(let value) = path.paint.fill { return value.channels }
            return nil
        }
        XCTAssertEqual(paints, [.init(1, 0, 0, 1), .init(0, 0, 1, 1)])
    }

    func testUseSkipsOnlyCyclicInstances() throws {
        let scene = try document(##"""
        <svg id="root" width="100" height="20">
          <defs>
            <g id="part">
              <use href="#part" x="30"/>
              <use id="first" href="#second"/>
              <use id="second" href="#first"/>
              <rect id="ink" width="10" height="10" aria-label="Repeated"/>
            </g>
          </defs>
          <use id="self" href="#self"/>
          <use href="#root"/>
          <use href="#part"/><use href="#part" x="20"/>
          <rect id="sibling" x="80" width="10" height="10"/>
        </svg>
        """##).scene()
        XCTAssertEqual(paths(scene).count, 3)
        let first = try XCTUnwrap(scene.hitTest(.init(x: 5, y: 5)))
        let second = try XCTUnwrap(scene.hitTest(.init(x: 25, y: 5)))
        XCTAssertEqual(first.instance.node, "ink")
        XCTAssertEqual(second.instance.node, "ink")
        XCTAssertEqual(first.instance.useChain.count, 1)
        XCTAssertEqual(second.instance.useChain.count, 1)
        XCTAssertNotEqual(first.instance.useChain, second.instance.useChain)
        XCTAssertEqual(scene.accessibility.map(\.instance), [first.instance, second.instance])
        XCTAssertNil(scene.hitTest(.init(x: 35, y: 5)))
        XCTAssertEqual(scene.hitTest(.init(x: 85, y: 5))?.instance.node, "sibling")
    }

    func testUseSkipsUnresolvedAndNonRenderingTargets() throws {
        let scene = try document(##"""
        <svg width="100" height="20" xmlns="http://www.w3.org/2000/svg"
             xmlns:f="urn:foreign" xmlns:l="http://www.w3.org/1999/xlink">
          <unknown id="unknown"><rect id="ink" width="10" height="10"/></unknown>
          <f:g><rect id="foreign" width="10" height="10"/></f:g>
          <linearGradient id="gradient"><stop id="stop" offset="0"/></linearGradient>
          <use/><use href="" l:href="#ink"/><use href="#"/><use href="#missing"/>
          <use href="#unknown"/><use href="#foreign"/><use href="#stop"/><use href="#gradient"/>
          <use l:href="#ink" x="20"/><rect id="sibling" x="80" width="10" height="10"/>
        </svg>
        """##).scene()
        XCTAssertEqual(paths(scene).count, 2)
        XCTAssertNil(scene.hitTest(.init(x: 5, y: 5)))
        XCTAssertEqual(scene.hitTest(.init(x: 25, y: 5))?.instance.node, "ink")
        XCTAssertEqual(scene.hitTest(.init(x: 85, y: 5))?.instance.node, "sibling")
        XCTAssertThrowsError(try document("<svg><use href='other.svg#id'/></svg>").scene()) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
    }

    func testUseCycleCanCloseThroughTargetChildren() throws {
        let scene = try document(##"""
        <svg width="100" height="20">
          <defs>
            <g id="outer">
              <g id="inner">
                <use id="nested" href="#intermediate" x="20"/>
                <rect id="inner-ink" width="10" height="10"/>
              </g>
              <rect id="outer-ink" x="10" width="10" height="10"/>
            </g>
            <use id="intermediate" href="#outer"/>
          </defs>
          <use href="#nested"/>
          <use href="#inner" x="40"/>
          <rect id="sibling" x="80" width="10" height="10"/>
        </svg>
        """##).scene()
        XCTAssertEqual(paths(scene).count, 5)
        XCTAssertEqual(scene.hitTest(.init(x: 25, y: 5))?.instance.node, "inner-ink")
        XCTAssertEqual(scene.hitTest(.init(x: 35, y: 5))?.instance.node, "outer-ink")
        XCTAssertEqual(scene.hitTest(.init(x: 45, y: 5))?.instance.node, "inner-ink")
        XCTAssertNil(scene.hitTest(.init(x: 65, y: 5)))
        XCTAssertEqual(scene.hitTest(.init(x: 75, y: 5))?.instance.node, "outer-ink")
        XCTAssertEqual(scene.hitTest(.init(x: 85, y: 5))?.instance.node, "sibling")
    }

    func testDoublePrecisionAndArcs() throws {
        let scene = try document("""
        <svg><path d="M1e-8 0 q1 2 2 0t2 0 C5 1 6 2 7 3 s1 1 2 0 A2 2 0 0 1 13 3z"/></svg>
        """).scene()
        let elements = try XCTUnwrap(paths(scene).first?.elements)
        XCTAssertEqual(elements.first, .move(.init(x: 1e-8, y: 0)))
        XCTAssertEqual(elements[2], .quad(.init(x: 3.00000001, y: -2), .init(x: 4.00000001, y: 0)))
        XCTAssertEqual(elements[4], .cubic(.init(x: 8, y: 4), .init(x: 8, y: 4), .init(x: 9, y: 3)))
        XCTAssertEqual(elements.count, 8)
        guard case let .cubic(_, _, end) = elements[6] else { return XCTFail() }
        XCTAssertEqual(end, Point2D(x: 13, y: 3))
        XCTAssertEqual(elements.last, .close)
    }

    func testShapesAndMedia() throws {
        let doc = try document("""
        <svg><circle cx="20" cy="20" r="10"/><ellipse rx="5" ry="6"/>
        <polygon points="0,0 2,0 1,2"/><polyline points="0,0 2,0 1,2"/>
        <line stroke="red" x2="12"/><rect width="1in" height="20" rx="5"/></svg>
        """)
        let sheets = try [CSSSheet("@media (max-width: 100px) { circle {display:none} }", source: "a.css")]
        let all = try paths(doc.scene(sheets: sheets))
        XCTAssertEqual(all.map { $0.elements.count }, [6, 6, 4, 3, 2, 10])
        XCTAssertEqual(try paths(doc.scene(viewport: .init(width: 90, height: 90), sheets: sheets)).count, 5)
    }

    func testInvalidShapeLengthsRecoverLocally() throws {
        let scene = try document(##"""
        <svg width="240" height="120">
          <filter id="flood" filterUnits="userSpaceOnUse" x="0" y="0" width="240" height="120">
            <feFlood flood-color="red"/>
          </filter>
          <rect width="120invalid" height="40"/>
          <rect width="80" height="-10" filter="url(#flood)"/>
          <rect width="calc(0px / 0)" height="40"/>
          <rect id="rounded" x="40" width="50" height="20" rx="-5" ry="18"/>
          <rect id="square" x="100" width="20" height="20" rx="-1" ry="invalid"/>
          <rect id="zero" x="130" width="20" height="20" rx="0" ry="8"/>
          <rect id="position" x="invalid" y="35" width="20" height="20"/>
          <ellipse id="ellipse" cx="75" cy="65" rx="-5" ry="15"/>
          <ellipse cx="180" cy="65" rx="-5" ry="-2"/>
          <circle cx="195" cy="60" r="-10"/>
          <rect id="last" x="200" width="20" height="20"/>
        </svg>
        """##).scene()
        let drawings = paths(scene)
        XCTAssertEqual(drawings.count, 6)
        XCTAssertFalse(scene.commands.contains { if case .beginGroup = $0 { return true }; return false })
        XCTAssertEqual(drawings.first?.elements.first, .move(.init(x: 58, y: 0)))
        XCTAssertEqual(scene.hitTest(.init(x: 65, y: 10))?.instance.node, "rounded")
        XCTAssertNil(scene.hitTest(.init(x: 41, y: 1)))
        XCTAssertEqual(scene.hitTest(.init(x: 101, y: 1))?.instance.node, "square")
        XCTAssertEqual(scene.hitTest(.init(x: 131, y: 1))?.instance.node, "zero")
        XCTAssertEqual(scene.hitTest(.init(x: 5, y: 40))?.instance.node, "position")
        XCTAssertEqual(scene.hitTest(.init(x: 63, y: 65))?.instance.node, "ellipse")
        XCTAssertNil(scene.hitTest(.init(x: 180, y: 65)))
        XCTAssertEqual(scene.hitTest(.init(x: 207, y: 10))?.instance.node, "last")
    }

    func testShapeLengthsUseInheritedAndRootFontContexts() throws {
        let scene = try document(##"""
        <svg width="260" height="140" font-size="20" line-height="30px">
          <g font-size="150%">
            <rect id="units" x="1em" y="1rem" width="calc(1cap + 1ex + 1ch + 1ic)"
                  height="calc(1lh + 1rlh)" line-height="2" rx="1ex"/>
          </g>
          <defs><rect id="tile" width="2em" height="calc(1lh + 1rlh)"/></defs>
          <use href="#tile" x="160" font-size="24"/>
        </svg>
        """##).scene()
        let drawings = paths(scene)
        XCTAssertEqual(drawings.count, 2)
        XCTAssertEqual(drawings.first?.elements.first, .move(.init(x: 45, y: 20)))
        XCTAssertEqual(scene.hitTest(.init(x: 115, y: 65))?.instance.node, "units")
        XCTAssertEqual(scene.hitTest(.init(x: 75, y: 109))?.instance.node, "units")
        XCTAssertNil(scene.hitTest(.init(x: 75, y: 111)))
        XCTAssertEqual(scene.hitTest(.init(x: 207, y: 59))?.instance.node, "tile")
        XCTAssertNil(scene.hitTest(.init(x: 209, y: 59)))
        XCTAssertNil(scene.hitTest(.init(x: 207, y: 61)))
    }

    func testVerticalShapeLengthsUseGlyphAdvanceOnTheInlineAxis() throws {
        struct VerticalMetrics: SVGTextProvider, SVGTextShaper, FontResources {
            let id = FontID(scope: .init(1, 1), instance: .init(1, 2))
            var fonts: Set<FontID> { [id] }

            func face(_ id: FontID) throws -> FontFace {
                try FontFace(id: id, metrics: .init(unitsPerEm: 1000, ascent: 0.8, descent: 0.2, leading: 0,
                                                    capHeight: 0.7, xHeight: 0.6))
            }
            func outline(_ glyph: GraphicsCore.GlyphID, in font: FontID) throws -> [PathElement2D]? { nil }
            func bitmap(_ glyph: GraphicsCore.GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
                throw FontError.invalidResource
            }
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout { throw FontError.invalidResource }

            func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
                let glyph = PositionedGlyph(id: .init(1), position: .init(x: 0, y: 0), advance: .init(x: 0, y: 17))
                let run = try GlyphRun(font: id, fontSize: font.size, glyphs: [glyph], orientation: font.orientation,
                                       runToUser: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
                return try TextBlob(drawingOnly: [run], fonts: self)
            }
        }
        let scene = try document("""
        <svg width="64" height="40">
          <g writing-mode="vertical-rl" font-size="20">
            <rect id="relative" x="1ch" y="1ex" width="1ic" height="1em"/>
          </g>
        </svg>
        """).scene(text: VerticalMetrics())
        XCTAssertEqual(paths(scene).first?.elements.first, .move(.init(x: 17, y: 12)))
        XCTAssertEqual(scene.hitTest(.init(x: 30, y: 15))?.instance.node, "relative")
        XCTAssertNil(scene.hitTest(.init(x: 35, y: 15)))
    }

    func testEmbeddedMediaReevaluatesWithViewport() throws {
        let doc = try document("""
        <svg><style media="print">rect { display: none }</style>
        <style media="(max-width: 100px)">rect { fill: red }</style>
        <rect width="10" height="10"/></svg>
        """)
        for width in [80.0, 200.0, 80.0] {
            let scene = try doc.scene(viewport: .init(width: width, height: 50))
            guard case .color(let color) = paths(scene).first?.paint.fill else { return XCTFail() }
            XCTAssertEqual(color.channels.x, width <= 100 ? 1 : 0)
        }
    }

    func testExplicitPathElementLimits() throws {
        let data = Data("""
        <svg><defs><path id="p" d="M0 0 L4 4 L8 0 Z"/></defs>
        <use href="#p"/><use href="#p" x="10"/></svg>
        """.utf8)
        func parse(_ n: Int) throws -> SVGDocument {
            try SVGDocument(data: data, source: "use.svg",
                            limits: SVGLimits(inputBytes: data.count, pathElements: n))
        }
        for n in [0, 3, 4_000_001] {
            XCTAssertThrowsError(try parse(n)) {
                guard case SVGError.limitExceeded = $0 else { return XCTFail() }
            }
        }
        let doc = try parse(4)
        XCTAssertThrowsError(try doc.scene()) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail() }
        }
        XCTAssertEqual(try paths(parse(8).scene()).count, 2)
    }

    func testDeepUseChainAndSiblingReuse() throws {
        let chain = (0..<200).map { "<use id='n\($0)' href='#n\($0 + 1)'/>" }.joined()
        let xml = "<svg><defs>\(chain)<rect id='n200' width='1' height='1'/></defs>" +
            "<use href='#n0'/><use href='#n0' x='2'/></svg>"
        XCTAssertThrowsError(try document(xml).scene()) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail() }
        }
        let scene = try document(xml, depth: 256).scene()
        XCTAssertEqual(paths(scene).count, 2)
        XCTAssertEqual(scene.hitTest(.init(x: 2.5, y: 0.5))?.instance.useChain.count, 201)
    }

    func testForbiddenInput() throws {
        for input in ["<!DOCTYPE svg><svg/>", "<svg onload='foo'/>", "<svg><script/></svg>",
                      "<svg><animate/></svg>", "<svg><image href='file:///a'/></svg>",
                      "<svg><use href='https://a'/></svg>", "<svg><g id='/0'/></svg>",
                      "<svg xmlns='urn:other'/>", "<svg><g></svg>"] {
            XCTAssertThrowsError(try document(input), input)
        }
        let doc = try document("<svg><image href='images/a.png'/><image href='images/a.png'/></svg>")
        XCTAssertEqual(doc.references.map(\.reference), ["images/a.png"])
        XCTAssertEqual(doc.references.first?.base, "images/a.svg")
        XCTAssertThrowsError(try doc.scene())
    }

    func testLiteralEntitiesRetainNamespacesAndAttributeQuoting() throws {
        let doc = try document("""
        <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "unused.dtd" [
          <!ENTITY ink "green">
          <!ENTITY label 'one "two"'>
          <!ENTITY drawing "<rect id='tile' width='10' height='10'/><use l:href='#tile' x='20'/>">
        ]>
        <svg width="40" height="20" xmlns:l="http://www.w3.org/1999/xlink">
          <g fill="&ink;" aria-label="&label;">&drawing;</g>
          <rect x="30" width="8" height="8" aria-label="&label;"/>
        </svg>
        """)
        let scene = try doc.scene()
        XCTAssertTrue(doc.references.isEmpty)
        XCTAssertEqual(paths(scene).count, 3)
        XCTAssertEqual(scene.hitTest(.init(x: 25, y: 5))?.instance.node, "tile")
        XCTAssertEqual(scene.accessibility.last?.label, "one \"two\"")
        guard case .color(let value) = paths(scene).first?.paint.fill else { return XCTFail("Expected entity fill") }
        XCTAssertEqual(value.channels, SIMD4(0, 128.0 / 255.0, 0, 1))
    }

    func testXMLDeclarationLimitsAndExternalResolutionPolicy() throws {
        let forbiddenDeclarations = [
            "<!DOCTYPE svg SYSTEM 'unused.dtd'><svg/>",
            "<!DOCTYPE svg [<!ENTITY lookup SYSTEM 'unused.svg'>]><svg/>",
            "<!DOCTYPE svg [<!ENTITY % lookup 'unused'>]><svg/>",
            "<!DOCTYPE svg [<!ENTITY a 'text'><!ENTITY b '&a;'>]><svg/>",
            "<!DOCTYPE svg [<!ENTITY a '&#x26;other;'>]><svg/>",
            "<!DOCTYPE svg [<!ATTLIST svg width CDATA '10'>]><svg/>",
            "<!DOCTYPE svg [<!ENTITY a '<script/>'>]><svg>&a;</svg>",
        ]
        for xml in forbiddenDeclarations {
            XCTAssertThrowsError(try document(xml), xml)
        }
        let repeated = String(repeating: "&label;", count: 10)
        let xml = "<!DOCTYPE svg [<!ENTITY label 'abcdefghijabcdefghijabcdefghij'>]><svg><title>\(repeated)</title></svg>"
        let data = Data(xml.utf8)
        XCTAssertThrowsError(try SVGDocument(data: data, source: "a.svg", limits: SVGLimits(inputBytes: data.count + 5))) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try document(xml, visits: 5)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }

    func testWindows1251NormalizesTextAndCDATA() throws {
        var bytes = Data("<?xml version='1.0' encoding='Windows-1251'?><svg><rect width='1' height='1'><title><![CDATA[".utf8)
        let greeting: [UInt8] = [0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2]
        bytes.append(contentsOf: greeting + [32] + greeting)
        bytes.append(contentsOf: "]]></title></rect></svg>".utf8)
        let doc = try SVGDocument(data: bytes, source: "a.svg", limits: SVGLimits())
        XCTAssertEqual(try doc.scene().accessibility.first?.label, "Привет Привет")
        XCTAssertThrowsError(try SVGDocument(
            data: Data("<?xml version='1.0' encoding='unrecognized'?><svg/>".utf8),
            source: "a.svg", limits: SVGLimits()))
        XCTAssertThrowsError(try document("<?xml version='1.0'encoding='Windows-1251'?><svg/>"))
        XCTAssertThrowsError(try SVGDocument(data: Data([0xEF, 0xBB, 0xBF]) + bytes,
                                            source: "a.svg", limits: SVGLimits()))
        XCTAssertNoThrow(try document("<?xml version='1.0' encoding='UTF-8' standalone='yes'?><svg/>"))
        XCTAssertThrowsError(try SVGDocument(
            data: bytes, source: "a.svg", limits: SVGLimits(inputBytes: bytes.count)))
    }

    func testExplicitNonpositiveRootSizeBuildsTransparentScene() throws {
        for size in ["width='-50' height='100'", "width='100' height='0'"] {
            let doc = try document("<svg \(size) viewBox='0 0 40 60'><rect width='20' height='20'/></svg>")
            XCTAssertNil(doc.intrinsicSize)
            let scene = try doc.scene(viewport: .init(width: 40, height: 60))
            XCTAssertEqual(scene.bounds.size, .init(width: 40, height: 60))
            XCTAssertTrue(scene.commands.isEmpty)
            XCTAssertNil(scene.hitTest(.init(x: 10, y: 10)))
        }
        let host = try document(##"<svg><use href="b.svg#root"/></svg>"##)
        let emptySVG = "<svg id='root' width='0' height='20'><rect width='10' height='10'/></svg>"
        let resources = ["images/b.svg": SVGResource(bytes: Data(emptySVG.utf8), revision: "fixture")]
        XCTAssertTrue(paths(try host.scene(resources: resources)).isEmpty)
    }

    func testEmptyViewBoxPreservesViewportWithoutIntrinsicRatio() throws {
        for box in ["3 -5 0 10", "0 0 10 0", "0 0 0 0"] {
            let body = "<rect width='20' height='20'/>"
            let doc = try document("<svg viewBox='\(box)'>\(body)</svg>")
            XCTAssertNil(doc.intrinsicSize)
            XCTAssertEqual(try doc.scene().bounds.size, .init(width: 300, height: 150))
            let scene = try doc.scene(viewport: .init(width: 40, height: 60))
            XCTAssertEqual(scene.bounds.size, .init(width: 40, height: 60))
            XCTAssertTrue(scene.commands.isEmpty)
            XCTAssertNil(scene.hitTest(.init(x: 10, y: 10)))
            let sized = try document("<svg width='72' height='36' viewBox='\(box)'>\(body)</svg>")
            XCTAssertEqual(sized.intrinsicSize, .init(width: 72, height: 36))
            XCTAssertTrue(try sized.scene().commands.isEmpty)
        }
    }

    func testBudgetsAndInvalidGeometry() throws {
        XCTAssertThrowsError(try document("<svg><g/></svg>", depth: 1))
        XCTAssertThrowsError(try document("<svg><g/></svg>", visits: 1))
        XCTAssertThrowsError(try SVGDocument(data: Data("<svg/>".utf8), source: "", limits: SVGLimits(inputBytes: 5)))
        for box in ["0 0 -1 1", "0 0 1 -1", "0 0 1"] {
            XCTAssertThrowsError(try document("<svg viewBox='\(box)'/>"))
        }
        XCTAssertThrowsError(try document("<svg><defs><g id='a'/></defs><use href='#a'/><use href='#a'/></svg>", visits: 5).scene())
        for d in ["L0 0", "M0 0 A1 1 0 2 1 4 5", "M0,0L1e999,1", "M,1,2", "M1 2Z3"] {
            XCTAssertThrowsError(try SVGDocument.pathData(d), d)
            XCTAssertEqual(try document("<svg><path d='\(d)'/></svg>").recovery.truncatedPaths, 1, d)
        }
        XCTAssertThrowsError(try document("<svg><text>Hello</text></svg>").scene())
    }

    func testNestedViewportsAndTransforms() throws {
        let doc = try document("""
        <svg viewBox="0 0 200 100" preserveAspectRatio="none">
          <svg x="10" y="5" width="100" height="40" viewBox="0 0 10 10" preserveAspectRatio="xMaxYMid meet">
            <rect id="r" width="100%" height="100%" transform="rotate(90 5 5)" aria-label="nested"/>
          </svg>
        </svg>
        """)
        let scene = try doc.scene(viewport: .init(width: 400, height: 100))
        let bounds = try XCTUnwrap(scene.accessibility.first?.bounds)
        XCTAssertEqual(bounds.origin.x, 140, accuracy: 1e-8)
        XCTAssertEqual(bounds.origin.y, 5, accuracy: 1e-8)
        XCTAssertEqual(bounds.size.width, 80, accuracy: 1e-8)
        XCTAssertEqual(bounds.size.height, 40, accuracy: 1e-8)
        XCTAssertEqual(scene.hitTest(.init(x: 150, y: 20))?.instance.node, "r")
        let malformed = try document("<svg width='20' height='20' transform='translate(5),,'><rect width='4' height='4'/></svg>")
        XCTAssertNotNil(try malformed.scene().hitTest(.init(x: 2, y: 2)))
    }

    func testSourceOrderAndReferences() throws {
        let doc = try document("""
        <svg><style>/*url(a)*/ rect { fill:url(b.svg#p) }</style>
          <g style="filter:url('fx.svg#mask')"/><image href="img.png"/><image href="img.png"/>
        </svg>
        """)
        XCTAssertEqual(doc.references.map(\.reference), ["b.svg#p", "fx.svg#mask", "img.png"])
        XCTAssertThrowsError(try document("<svg style='fill:url(https://invalid.example/a)'/>"))
        XCTAssertEqual(try document("<svg><defs><path d='M0'/></defs></svg>").recovery.truncatedPaths, 1)
    }

    func testBalancedGroupsAndSurfaceLimit() throws {
        let xml = "<svg width='20' height='10'><g opacity='.5'><rect width='5' height='5'/></g></svg>"
        let scene = try document(xml).scene()
        var stack: [String] = []
        for command in scene.commands {
            switch command {
            case .push: stack.append("transform")
            case .pop: XCTAssertEqual(stack.popLast(), "transform")
            case .beginGroup(let group):
                XCTAssertEqual(group.opacity, 0.5)
                stack.append("group")
            case .endGroup: XCTAssertEqual(stack.popLast(), "group")
            default: break
            }
        }
        XCTAssertTrue(stack.isEmpty)
        let limited = try SVGDocument(data: Data(xml.utf8), source: "", limits: SVGLimits(surfaceBytes: 799))
        XCTAssertThrowsError(try limited.scene()) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail() }
        }
    }

    func testCancelledScene() async throws {
        let doc = try document("<svg><circle r='10'/></svg>")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try doc.scene()
        }
        do { _ = try await task.value; XCTFail("Cancelled scene published") }
        catch is CancellationError {}
    }

    func testExternalTiger() throws {
        let url = ProcessInfo.processInfo.environment["MVG_TIGER"].map { URL(fileURLWithPath: $0) }
            ?? Bundle.module.url(forResource: "tiger", withExtension: "svg", subdirectory: "Fixtures")
        guard let url else { throw XCTSkip("Supply tiger.svg via MVG_TIGER or the local Fixtures directory") }
        let doc = try SVGDocument(data: Data(contentsOf: url), source: "tiger.svg", limits: SVGLimits())
        let scene = try doc.scene()
        let result = paths(scene)
        XCTAssertEqual(scene.bounds.size, .init(width: 495, height: 510))
        XCTAssertEqual(result.count, 301)
        let first = try XCTUnwrap(result.first)
        XCTAssertEqual(first.elements.first, .move(.init(x: 66.1946, y: 278.852)))
        guard case .color(let fill) = first.paint.fill else { return XCTFail() }
        XCTAssertEqual(fill.channels, .init(repeating: 1))
        XCTAssertEqual(result.dropFirst().first?.paint.style?.width, 0.164951)
    }
}

extension SVGTests {
    func testDecimalScannerRoundTripAndFallback() throws {
        for token in ["+.5", "2.", "-.125", "999999999999999", ".123456789012345",
                      "1.2345678901234567890123456789", "00000000000000000000000123",
                      "-3.1e-120", "+1E+14", "4.9406564584124654e-324"] {
            let scene = try document("<svg><path d='M0 0 H\(token)'/></svg>").scene()
            guard case .line(let point) = paths(scene).first?.elements.last else { return XCTFail(token) }
            XCTAssertEqual(point.x.bitPattern, try XCTUnwrap(Double(token)).bitPattern, token)
        }
        for token in [".", "+.", "-", "1e", "1e+", "1e400"] {
            XCTAssertThrowsError(try SVGDocument.pathData("M\(token) 1"), token)
            XCTAssertEqual(try document("<svg><path d='M\(token) 1'/></svg>").recovery.truncatedPaths, 1, token)
        }
    }

    func testSiblingStyleScopeAndSelectors() throws {
        let shapes = (0..<10).map { "<path id='p\($0)' d='M\($0) 0h1v1z'/>" }.joined()
        let doc = try document("""
            <svg><defs><g id='group'>\(shapes)<path style='fill:lime' d='M0 0h2v1z'/></g></defs>
            <use href='#group' fill='#ff0000'/><use href='#group' x='20' fill='#0000ff'/></svg>
            """)
        for styled in [false, true] {
            let sheets = try styled ? [CSSSheet("#p4 { fill: #ffffff }", source: "a.css")] : []
            let values = paths(try doc.scene(sheets: sheets)).compactMap { p -> SIMD4<Double>? in
                if case .color(let v) = p.paint.fill { return v.channels }
                return nil
            }
            XCTAssertEqual(values.count, 22)
            for (index, value) in values.enumerated() {
                let expected: SIMD4<Double>
                if index % 11 == 10 { expected = .init(0, 1, 0, 1) }
                else if styled && index % 11 == 4 { expected = .init(repeating: 1) }
                else { expected = index < 11 ? .init(1, 0, 0, 1) : .init(0, 0, 1, 1) }
                XCTAssertEqual(value, expected)
            }
        }
    }

    func testSiblingGradientUsesEachPathBounds() throws {
        let shapes = (1...10).map { "<path fill='url(#g)' d='M0 0h\($0)v3z'/>" }.joined()
        let scene = try document("""
            <svg><defs><linearGradient id='g'><stop stop-color='red'/>
            <stop offset='1' stop-color='blue'/></linearGradient></defs><g>\(shapes)</g></svg>
            """).scene()
        let scales = paths(scene).compactMap { item -> Double? in
            if case .gradient(let g) = item.paint.fill { return g.toUser.a }
            return nil
        }
        XCTAssertEqual(scales, (1...10).map(Double.init))
    }
}

extension SVGTests {
    func testDocumentRetainsCompleteSegmentsOnly() throws {
        let doc = try document("""
        <svg width="100" height="100">
          <path d="M1 2L3 4 5 6 7#9 M20 20L30 30"/>
          <polygon points="0 0 5 0 5 5 9"/>
          <polyline points="1,2 3,4 bad 5,6"/>
          <path d="M0 0L5 5A10 10 0 3 1 50 50"/>
          <rect id="after" x="80" y="80" width="10" height="10"/>
        </svg>
        """)
        XCTAssertEqual(doc.recovery.truncatedPaths, 4)
        let scene = try doc.scene()
        let elements = paths(scene).map(\.elements)
        XCTAssertEqual(Array(elements.prefix(4)).map(\.count), [3, 4, 2, 2])
        XCTAssertEqual(scene.hitTest(.init(x: 85, y: 85))?.instance.node, "after")
        let limits = try SVGLimits(inputBytes: 4096, pathElements: 2)
        for shape in ["<path d='M0 0L1 1 2 2'/>", "<polygon points='0 0 1 1 2 2'/>"] {
            XCTAssertThrowsError(try SVGDocument(data: Data("<svg>\(shape)</svg>".utf8), source: "x", limits: limits)) {
                guard case SVGError.limitExceeded = $0 else { return XCTFail("lost quota error") }
            }
        }
    }

    func testDuplicateIDAndForeignSubtrees() throws {
        let doc = try document("""
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:f="urn:other" width="100" height="40">
          <f:g id="r"><rect width="100" height="40"/><image href="unused.png"/></f:g>
          <rect xmlns="" width="100" height="40"/>
          <rect id="r" width="10" height="10"/>
          <rect id="r" x="20" width="15" height="10"/>
          <use href="#r" x="50"/>
        </svg>
        """)
        XCTAssertTrue(doc.references.isEmpty)
        XCTAssertEqual(doc.recovery.duplicateIDs, 1)
        XCTAssertEqual(doc.recovery.foreignSubtrees, 2)
        let scene = try doc.scene()
        XCTAssertEqual(scene.hitTest(.init(x: 5, y: 5))?.instance.node, "r")
        XCTAssertEqual(scene.hitTest(.init(x: 25, y: 5))?.instance.node, "/0/1")
        XCTAssertEqual(scene.hitTest(.init(x: 55, y: 5))?.instance.node, "r")
        XCTAssertNil(scene.hitTest(.init(x: 75, y: 5)))
        let skipped = "<svg><g xmlns='urn:other'><g/></g></svg>"
        XCTAssertThrowsError(try document(skipped, depth: 2))
        XCTAssertThrowsError(try document(skipped, visits: 2))
        XCTAssertThrowsError(try document("<svg><g xmlns='urn:other'><script/></g></svg>"))
    }
}

extension SVGTests {
    func testUseMatchesDefinitionTreeButInheritsInstancePaint() throws {
        let drawing = try document(##"""
        <svg version="1.1" width="80" height="20">
          <style>
            .source > rect:first-child { fill: blue }
            .source > rect + rect { fill: lime }
            #host rect, rect:root { fill: black }
          </style>
          <defs><g class="source" display="none" fill="black">
            <rect id="first" width="10" height="10"/>
            <rect id="second" width="10" height="10"/>
            <path id="plain" d="M0 0H10V10H0Z"/>
          </g></defs>
          <use id="host" href="#first"/>
          <use href="#second" x="20"/>
          <use href="#plain" x="40" fill="red"/>
          <use href="#plain" x="60" fill="lime"/>
        </svg>
        """##).scene()
        let colors = paths(drawing).compactMap { path -> SIMD4<Double>? in
            guard case .color(let color) = path.paint.fill else { return nil }
            return color.channels
        }
        XCTAssertEqual(colors, [SIMD4(0, 0, 1, 1), SIMD4(0, 1, 0, 1), SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1)])
        XCTAssertEqual(drawing.hitTest(.init(x: 25, y: 5))?.instance.node, "second")
    }

    func testBasicTextRequiresATextProvider() throws {
        let drawing = try document("""
        <svg width="20" height="10"><switch>
          <text requiredFeatures="http://www.w3.org/TR/SVG11/feature#BasicText">A</text>
          <rect id="fallback" width="20" height="10"/>
        </switch></svg>
        """).scene()
        XCTAssertEqual(drawing.hitTest(.init(x: 5, y: 5))?.instance.node, "fallback")
    }
}

extension SVGTests {
    func testLinearFilterAndDisplayImageCacheIsolation() throws {
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAABGdBTUEAAYagMeiWXwAAAAxJREFUeJxjaJjJAAACtgEaTN8ZVwAAAABJRU5ErkJggg=="
        let resources = ["images/map.png": SVGResource(bytes: try XCTUnwrap(Data(base64Encoded: png)), revision: "1")]
        let display = "<image href='map.png' width='8' height='8'/>"
        let filter = "<rect width='8' height='8' filter='url(#f)'/>"
        for body in [display + filter, filter + display] {
            let doc = try document("""
            <svg width="8" height="8"><filter id="f"><feImage href="map.png"/></filter>\(body)</svg>
            """)
            let scene = try doc.scene(resources: resources, text: SVGHarfBuzzProvider())
            let images = scene.resources.images.values
            XCTAssertEqual(images.count, 2)
            XCTAssertEqual(images.first { $0.space == .linearSRGB }?.bytes, [128, 153, 0, 255])
            XCTAssertEqual(images.first { $0.space == .sRGB }?.bytes, [188, 203, 0, 255])
        }
    }
}

extension SVGTests {
    func testCSSPathCascadeAndInstanceGeometry() throws {
        let scene = try document("""
        <svg width="80" height="48">
          <style>#a { d: path('M4 2h12v8H4z') !important } #b { d: path('M4 15h20v8H4z') }</style>
          <path id="a" d="M50 4h20v6H50z" style="d:none"/>
          <path id="b" style="d:path(unquoted)"/>
          <path d="M50 4h20v6H50z" style="d:initial"/>
          <path d="M50 4h20v6H50z" style="d:none"/>
          <defs><path id="tile" style="d:var(--shape)"/></defs>
          <use href="#tile" style="--shape:path('M2 30h8v8H2z')"/>
          <use href="#tile" style="--shape:path('M40 30h16v8H40z')"/>
        </svg>
        """).scene()
        let drawings = paths(scene)
        XCTAssertEqual(drawings.count, 4)
        XCTAssertEqual(drawings.first?.elements, [.move(.init(x: 4, y: 2)), .line(.init(x: 16, y: 2)),
            .line(.init(x: 16, y: 10)), .line(.init(x: 4, y: 10)), .close])
        XCTAssertEqual(scene.hitTest(.init(x: 20, y: 18))?.instance.node, "b")
        XCTAssertNil(scene.hitTest(.init(x: 56, y: 6)))
        for x in [5.0, 52.0] {
            XCTAssertEqual(scene.hitTest(.init(x: x, y: 34))?.instance.node, "tile")
        }
        XCTAssertNil(scene.hitTest(.init(x: 28, y: 34)))
    }

    func testCSSPathReplacesArcMarkerVertices() throws {
        let drawing = try document("""
        <svg width="140" height="80">
          <marker id="m"><rect width="2" height="2"/></marker>
          <g marker-mid="url(#m)" stroke="red">
            <path d="M10 30H30H50" style="d:path('M60 30 A20 20 0 0 1 100 30 L120 30')"/>
            <path d="M60 60 A20 20 0 0 1 100 60 L120 60" style="d:path('M10 60H30H50')"/>
          </g>
        </svg>
        """).scene()
        let vertices = drawing.commands.compactMap { command -> Double? in
            guard case .push(let key, let transform) = command, key.node == "marker-placement" else { return nil }
            return transform.tx
        }
        XCTAssertEqual(vertices, [100, 30])
    }

    func testCSSPathElementBudget() throws {
        let data = Data("<svg><path style=\"d:path('M0 0H4V4Z')\"/></svg>".utf8)
        let doc = try SVGDocument(data: data, source: "budget.svg", limits: SVGLimits(inputBytes: data.count, pathElements: 3))
        XCTAssertThrowsError(try doc.scene()) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }
}

extension SVGTests {
    func testPathBearingGeometryAndTangents() throws {
        let rectangle: [PathElement2D] = [
            .move(.init(x: 20, y: 150)), .line(.init(x: 20, y: 30)),
            .line(.init(x: 160, y: 30)), .line(.init(x: 160, y: 150)), .close
        ]
        for d in ["M20 150 B-90 h120 B0 h140 B90 h120z", "M20 150 b-90 h120 b90 h140 b90 h120z"] {
            XCTAssertEqual(try SVGDocument.pathData(d), rectangle)
        }
        let cases = [
            ("M1 2 B450 m3 4 l5 6 v7 H9 V10", "M1 2 M5 5 L11 10 L18 10 H9 V10"),
            ("M0 0 B90 c1 2 3 4 5 6 q1 2 3 4", "M0 0 C2 1 4 3 6 5 Q8 6 10 8"),
            ("M0 0 B90 a12 8 15 0 1 10 4", "M0 0 A12 8 105 0 1 4 10"),
            ("M0 0 V10 b0 h8", "M0 0 V10 V18"),
            ("M0 0 C4 2 4 8 4 8 b-90 h6", "M0 0 C4 2 4 8 4 8 H10"),
            ("M0 0 Q4 0 4 6 b0 h2", "M0 0 Q4 0 4 6 V8"),
            ("M1 1 V9 z b0 h3", "M1 1 V9 z V-2"),
            ("M1 1 B90 180 b-45,-45 h4", "M1 1 V5")
        ]
        for (d, expected) in cases {
            XCTAssertEqual(try SVGDocument.pathData(d), try SVGDocument.pathData(expected), d)
        }
        let diagonal = try SVGDocument.pathData("M0 0 B45 h10")
        guard case .line(let end) = diagonal.last else { return XCTFail() }
        XCTAssertEqual(end.x, sqrt(50), accuracy: 1e-12)
        XCTAssertEqual(end.y, sqrt(50), accuracy: 1e-12)
    }

    func testPathBearingRecoveryAndBudget() throws {
        for d in ["B90 M1 1", "M1 1 b", "M1 1 B1e999", "M1 1 B,90"] {
            XCTAssertThrowsError(try SVGDocument.pathData(d), d)
        }
        let doc = try document("<svg><path d='M1 2 H5 B90 h4 b'/></svg>")
        XCTAssertEqual(doc.recovery.truncatedPaths, 1)
        XCTAssertEqual(paths(try doc.scene()).first?.elements.last, .line(.init(x: 5, y: 6)))
        let bytes = Data("<svg><path d='M1 2 B1 2 3 4'/></svg>".utf8)
        XCTAssertThrowsError(try SVGDocument(data: bytes, source: "bearing.svg",
                                             limits: SVGLimits(inputBytes: bytes.count, pathElements: 4))) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }
}

extension SVGTests {
    func testUseCurrentColorResolvesPerRecipientAcrossForwarding() throws {
        for version in ["", "version='1.1'"] {
            let scene = try document("""
            <svg \(version) width="64" height="32">
              <defs>
                <g id="pair" color="lime" fill="context-stroke" stroke="context-fill">
                  <rect width="12" height="12"/>
                  <rect x="16" width="12" height="12" color="blue"/>
                </g>
                <use id="swap" href="#pair" fill="context-stroke" stroke="context-fill"/>
              </defs>
              <use href="#swap" color="red" fill="CurrentColor" stroke="purple"/>
            </svg>
            """).scene()
            let items = paths(scene)
            XCTAssertEqual(items.count, 2)
            for (index, item) in items.enumerated() {
                guard case .color(let fill) = item.paint.fill, case .color(let stroke) = item.paint.stroke else {
                    return XCTFail("Missing context paint")
                }
                let local = index == 0 ? SIMD4<Double>(0, 1, 0, 1) : SIMD4<Double>(0, 0, 1, 1)
                XCTAssertEqual(fill.channels, version.isEmpty ? local : SIMD4(1, 0, 0, 1))
                XCTAssertEqual(stroke.channels, SIMD4(128.0 / 255, 0, 128.0 / 255, 1))
            }
        }
    }
}

extension SVGTests {
    func testSiblingStackLevelsAndHits() throws {
        let drawing = try document("""
        <svg width="64" height="32" style="--top: 3">
          <style>
            #top { z-index: var(--top) !important }
            #low { z-index: -2; z-index: 1.5 }
            rect:nth-of-type(3) { fill: blue }
          </style>
          <rect id="top" width="12" height="16" fill="red" style="z-index:-4"/>
          <rect id="first" width="24" height="16" fill="lime"/>
          <rect id="last" width="32" height="16" style="z-index:auto"/>
          <rect id="low" width="48" height="16" fill="yellow"/>
        </svg>
        """).scene()
        let colors = paths(drawing).compactMap { item -> SIMD4<Double>? in
            if case .color(let color) = item.paint.fill { return color.channels }
            return nil
        }
        XCTAssertEqual(colors, [.init(1, 1, 0, 1), .init(0, 1, 0, 1), .init(0, 0, 1, 1), .init(1, 0, 0, 1)])
        for (x, id) in [(6, "top"), (18, "last"), (40, "low")] {
            XCTAssertEqual(drawing.hitTest(.init(x: Double(x), y: 8))?.instance.node, id)
        }
    }

    func testStackLevelsStayLocalToUseAndSwitch() throws {
        let drawing = try document("""
        <svg width="48" height="24">
          <defs><g id="pair">
            <rect id="inner" width="32" height="20" z-index="9"/>
            <rect id="back" width="32" height="20"/>
          </g></defs>
          <switch z-index="1">
            <rect id="chosen" width="12" height="20" z-index="2"/>
            <rect id="ignored" width="32" height="20" z-index="-2"/>
          </switch>
          <use href="#pair"/>
        </svg>
        """).scene()
        XCTAssertEqual(drawing.hitTest(.init(x: 6, y: 6))?.instance.node, "chosen")
        XCTAssertEqual(drawing.hitTest(.init(x: 20, y: 6))?.instance.node, "inner")
    }
}

extension SVGTests {
    func testPathLengthCalibratesDashesPerGeometry() throws {
        let siblings = (1...8).map { i in
            "<path d='M0 \(i)H\(10 * i)' pathLength='5'/>"
        }.joined()
        let drawing = try document("""
        <svg width="100" height="100" stroke="#000" fill="none" stroke-dasharray="1 2" stroke-dashoffset="-1">
          <g>\(siblings)</g>
          <rect width="30" height="10" pathLength="40" style="path-length: 10px; path-length: -2px"/>
          <line x2="80" pathLength="10" style="path-length: none"/>
          <line x2="80" pathLength="-1"/>
          <line x2="80" pathLength="10" stroke-dasharray="1 5%" stroke-dashoffset="2%"/>
          <line x2="80" pathLength="10" stroke-dasharray="calc(1px + 5%) 1"/>
        </svg>
        """).scene()
        let pens = paths(drawing).compactMap { $0.paint.style }
        guard pens.count == 13 else { return XCTFail("Expected 13 pens, got \(pens.count)") }
        for i in 0..<8 {
            let scale = Double(i + 1) * 2
            XCTAssertEqual(pens[i].dash, [scale, scale * 2])
            XCTAssertEqual(pens[i].phase, scale * 2)
        }
        XCTAssertEqual(pens[8].dash, [8, 16])
        XCTAssertEqual(pens[9].dash, [1, 2])
        XCTAssertEqual(pens[10].dash, [1, 2])
        XCTAssertEqual(pens[11].dash, [8, 5])
        XCTAssertEqual(pens[11].phase, 2)
        XCTAssertEqual(pens[12].dash, [13, 8])
    }
}

extension SVGTests {
    func testUseShadowSelectorsAndInstanceInheritance() throws {
        let drawing = try document(##"""
        <svg width="80" height="20">
          <style>
            .source > rect:first-child { fill: blue }
            .source > rect + rect { fill: lime }
            use rect, rect:root, :nth-child(n of defs rect), :nth-last-child(n of defs rect) { opacity: 0 }
          </style>
          <defs><g class="source" id="pair">
            <rect id="a" width="10" height="10"/>
            <rect id="b" x="10" width="10" height="10"/>
          </g><use id="nested" href="#b"/></defs>
          <use href="#a" fill="red"/>
          <use href="#nested" fill="yellow"/>
          <use href="#pair" x="20" fill="red"/>
        </svg>
        """##).scene()
        let colors = paths(drawing).compactMap { path -> SIMD4<Double>? in
            guard case .color(let color) = path.paint.fill else { return nil }
            return color.channels
        }
        XCTAssertEqual(colors, [SIMD4(1, 0, 0, 1), SIMD4(1, 1, 0, 1), SIMD4(0, 0, 1, 1), SIMD4(0, 1, 0, 1)])
        XCTAssertEqual(drawing.hitTest(.init(x: 15, y: 5))?.instance.node, "b")
    }

    func testUseFragmentDecodedOnceAfterSplitting() throws {
        let drawing = try document(##"""
        <svg width="80" height="10">
          <defs>
            <rect id="文 #+" width="10" height="10"/>
            <rect id="a%20b" width="10" height="10"/>
            <rect id="a b" width="10" height="10"/>
            <use id="loop" href="#%6Coop"/>
          </defs>
          <use href="#%E6%96%87%20%23+"/>
          <use x="10" href="#a%2520b"/>
          <use x="20" href="#a%20b"/>
          <use x="30" href="#loop"/>
          <use x="40" href="other.svg#a%20b"/>
        </svg>
        """##).scene(resources: [
            "images/other.svg": SVGResource(bytes: Data("<svg><rect id='a b' width='10' height='10'/></svg>".utf8), revision: "1")
        ])
        XCTAssertEqual(paths(drawing).count, 4)
        XCTAssertEqual(drawing.hitTest(.init(x: 5, y: 5))?.instance.node, "文 #+")
        XCTAssertEqual(drawing.hitTest(.init(x: 15, y: 5))?.instance.node, "a%20b")
        XCTAssertEqual(drawing.hitTest(.init(x: 25, y: 5))?.instance.node, "a b")
        XCTAssertNil(drawing.hitTest(.init(x: 35, y: 5)))
        XCTAssertEqual(drawing.hitTest(.init(x: 45, y: 5))?.instance.node, "a b")
    }
}

extension SVGTests {
    func testUseStackingMatchesOnlyInsideTheCurrentInstance() throws {
        let drawing = try document(##"""
        <svg width="32" height="16">
          <style>
            :nth-last-child(1 of .pair > rect) { z-index: 2 }
            defs #front, use #front { z-index: 3 }
          </style>
          <defs><g id="pair" class="pair">
            <rect id="front" width="16" height="16" z-index="1"/>
            <rect id="back" width="16" height="16"/>
          </g></defs>
          <use href="#pair"/>
        </svg>
        """##).scene()
        XCTAssertEqual(drawing.hitTest(.init(x: 8, y: 8))?.instance.node, "back")
    }
}

extension SVGTests {
    func testPixelTranslationInNestedViewportAndStylesheet() throws {
        let scene = try document("""
        <svg width="300" height="200">
          <style>#moved { transform: translate(29px, 11px) }</style>
          <svg width="50" height="50" overflow="hidden" style="transform:translate(100px,50px) scale(2)">
            <rect id="nested" width="70" height="70"/>
          </svg>
          <rect id="moved" x="140" y="130" width="40" height="10" transform="translate(0 0)"/>
        </svg>
        """).scene()
        XCTAssertNil(scene.hitTest(.init(x: 25, y: 25)))
        XCTAssertEqual(scene.hitTest(.init(x: 101, y: 51))?.instance.node, "nested")
        XCTAssertEqual(scene.hitTest(.init(x: 199, y: 139))?.instance.node, "nested")
        XCTAssertNil(scene.hitTest(.init(x: 201, y: 139)))
        XCTAssertEqual(scene.hitTest(.init(x: 208, y: 150))?.instance.node, "moved")
        XCTAssertNil(scene.hitTest(.init(x: 210, y: 150)))
    }

    func testPixelTranslationSyntaxAndTransformOrder() throws {
        let scene = try document("""
        <svg width="100" height="60">
          <rect id="one" width="2" height="2" style="transform:scale(2) translate(10.5PX)"/>
          <rect id="two" y="10" width="2" height="2" style="transform:translate(3e1px,-2px)"/>
          <rect id="legacy" y="20" width="2" height="2" transform="translate(40 0)"/>
          <rect id="invalid" y="30" width="2" height="2" style="transform:translate(10px) scale(2px)"/>
          <rect id="joined" y="40" width="2" height="2" style="transform:translate(20px-5px)"/>
        </svg>
        """).scene()
        for (x, y, id) in [(22, 1, "one"), (31, 9, "two"), (41, 21, "legacy"),
                           (1, 31, "invalid"), (1, 41, "joined")] {
            XCTAssertEqual(scene.hitTest(.init(x: Double(x), y: Double(y)))?.instance.node, id)
        }
    }
}
