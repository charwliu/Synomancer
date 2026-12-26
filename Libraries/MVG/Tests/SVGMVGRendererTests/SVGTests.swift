import Foundation
import CoreText
import Metal
import ImageIO
import XCTest
import SVG
import SVGSystemRenderer
import SVGMVGRenderer
import GraphicsCore
import GraphicsCoreHB
@testable import MVG

private func viewport(_ data: Data, viewport: Size2D? = nil) throws -> SVGMVGDocument {
    let document = try SVGDocument(data: data, source: "fixture.svg", limits: SVGLimits())
    return try SVGMVGDocument(scene: document.scene(viewport: viewport, text: SVGCoreTextProvider()))
}

private func imageBytes(_ texture: any MTLTexture) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    data.withUnsafeMutableBytes {
        texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                         from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    }
    return data
}

private func document(_ body: String) throws -> SVGMVGDocument {
    try viewport(Data("<svg xmlns:xlink='http://www.w3.org/1999/xlink' viewBox='0 0 100 80'>\(body)</svg>".utf8))
}

private func renderSVG(_ doc: SVGMVGDocument, tile: PixelRect? = nil) async throws -> [UInt8] {
    let renderer = try MVGRenderer()
    let canvas = PixelRect(x: 0, y: 0, width: Int(doc.bounds.width), height: Int(doc.bounds.height))
    let page = try await doc.page(at: 0)
    let list = try await page.displayList()
    let result = try await renderer.renderOutput(list, options: .init(canvas: canvas, pageToPixels: .identity,
        region: tile ?? canvas), indexed: tile != nil)
    if let path = ProcessInfo.processInfo.environment["MVG_SVG_OUTPUT"], canvas.width == 990 {
        let url = URL(fileURLWithPath: path)
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(output, try VectorRenderer.snapshot(result.texture), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))
    }
    return imageBytes(result.texture)
}

private func renderSystemSVG(_ scene: SVGScene, width: Int, height: Int) throws -> [UInt8] {
    let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)
    try SVGSystemRenderer.draw(scene, in: context)
    context.flush()
    return try withExtendedLifetime(context) {
        Array(UnsafeRawBufferPointer(start: try XCTUnwrap(context.data), count: width * height * 4))
    }
}

final class SVGTests: XCTestCase, @unchecked Sendable {
    func testSVGGradientPadAndConcentricCircleBoundaries() async throws {
        let cases = [
            (#"<linearGradient id="g" x1=".25" x2=".75"><stop offset="0" stop-color="black"/><stop offset="0" stop-color="red"/><stop offset="0" stop-color="gray"/><stop offset="1" stop-color="white"/></linearGradient>"#,
             [(10, 50, 0, 255), (35, 50, 155, 255), (90, 50, 255, 255)]),
            (#"<radialGradient id="g" fr=".5"><stop stop-color="black"/><stop offset="1" stop-color="white"/></radialGradient>"#,
             [(4, 4, 0, 0), (50, 50, 0, 0)]),
            (#"<radialGradient id="g" fr=".5"><stop stop-color="gray"/></radialGradient>"#,
             [(4, 4, 128, 255), (50, 50, 128, 255)]),
            (#"<radialGradient id="g" fr=".7"><stop stop-color="black"/><stop offset="1" stop-color="white"/></radialGradient>"#,
             [(0, 0, 0, 255), (4, 4, 72, 255), (17, 4, 180, 255), (50, 50, 255, 255)]),
        ]
        for (gradient, samples) in cases {
            let xml = """
            <svg width="100" height="100">\(gradient)
              <rect width="100" height="100" fill="url(#g) red"/>
            </svg>
            """
            let scene = try SVGDocument(data: Data(xml.utf8), source: "gradient-boundaries.svg",
                                        limits: SVGLimits()).scene()
            let system = try renderSystemSVG(scene, width: 100, height: 100)
            let metal = try await renderSVG(SVGMVGDocument(scene: scene))
            for (backend, bytes) in [("system", system), ("metal", metal)] {
                for (x, y, gray, alpha) in samples {
                    let i = (y * 100 + x) * 4
                    XCTAssertEqual(Int(bytes[i + 3]), alpha, "\(backend), (\(x),\(y))")
                    for channel in bytes[i..<(i + 3)] {
                        XCTAssertEqual(Double(channel), Double(gray), accuracy: 3, "\(backend), (\(x),\(y))")
                    }
                }
            }
        }
    }

    func testEmptyFilterClearsItsInputAndAllowsLaterSourceGeneration() async throws {
        let xml = """
        <svg width="100" height="80">
          <filter id="empty"><title>No filter primitives</title></filter>
          <filter id="degenerate" filterUnits="userSpaceOnUse" primitiveUnits="objectBoundingBox"
                  width="100" height="80"/>
          <filter id="flood"><feFlood flood-color="lime"/></filter>
          <rect id="filtered" x="4" y="4" width="16" height="20" fill="red" filter="url(#empty)"/>
          <rect x="26" y="4" width="16" height="20" fill="red"
                filter="url(#flood) url(#empty) blur(1px)"/>
          <rect x="48" y="4" width="16" height="20" fill="red" filter="url(#empty) url(#flood)"/>
          <rect x="70" y="4" width="16" height="20" fill="red" filter="url(#empty) url(#missing)"/>
          <line x1="4" y1="44" x2="90" y2="44" stroke="red" stroke-width="6" filter="url(#degenerate)"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "empty-filter.svg", limits: SVGLimits()).scene()
        XCTAssertEqual(scene.hitTest(.init(x: 12, y: 12))?.instance.node, "filtered")
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        for (backend, bytes) in [("system", system), ("metal", metal)] {
            for (x, y) in [(12, 12), (34, 12), (12, 44)] {
                XCTAssertEqual(bytes[(y * 100 + x) * 4 + 3], 0, "\(backend), (\(x),\(y))")
            }
            let flood = (12 * 100 + 56) * 4
            XCTAssertEqual(Array(bytes[flood..<(flood + 4)]), [0, 255, 0, 255], backend)
            let original = (12 * 100 + 78) * 4
            XCTAssertEqual(Array(bytes[original..<(original + 4)]), [255, 0, 0, 255], backend)
        }
    }

    func testRootViewportUsesCascadedGeometryAndRespectsHostSize() async throws {
        func document(_ xml: String) throws -> SVGDocument {
            try SVGDocument(data: Data(xml.utf8), source: "root-size.svg", limits: SVGLimits())
        }
        let source = try document("""
        <svg id="root" width="250" height="180" viewBox="0 0 100 60"
             style="--root-height: 12em; height: var(--root-height); font-size: 10px">
          <style>#root { width: 200px; }</style>
          <rect id="box" writing-mode="vertical-rl" x="5vi" y="5vb" width="10vi" height="10vb" fill="green"/>
        </svg>
        """)
        let actual = try source.scene()
        let explicit = try document("""
        <svg width="200" height="120" viewBox="0 0 100 60">
          <rect x="6" y="10" width="12" height="20" fill="green"/>
        </svg>
        """).scene()
        XCTAssertEqual(actual.bounds.size, .init(width: 200, height: 120))
        XCTAssertEqual(actual.hitTest(.init(x: 14, y: 22))?.instance.node, "box")
        XCTAssertNil(actual.hitTest(.init(x: 38, y: 22)))
        let system = try renderSystemSVG(actual, width: 200, height: 120)
        XCTAssertTrue(try system == renderSystemSVG(explicit, width: 200, height: 120))
        let metal = try await renderSVG(SVGMVGDocument(scene: actual))
        let expectedMetal = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == expectedMetal)

        let supplied = try source.scene(viewport: .init(width: 240, height: 144))
        XCTAssertEqual(supplied.bounds.size, .init(width: 240, height: 144))
        let hidden = try document("""
        <svg width="100" height="50" style="width: 0%"><rect width="50" height="50"/></svg>
        """).scene(viewport: .init(width: 100, height: 50))
        XCTAssertTrue(hidden.commands.isEmpty)
        let relative = try document(#"<svg width="20em" height="12em" font-size="10"/>"#).scene()
        XCTAssertEqual(relative.bounds.size, .init(width: 200, height: 120))
        let logical = try document(#"<svg width="50vi" height="50vb" writing-mode="vertical-rl"/>"#)
        XCTAssertNil(logical.intrinsicSize)
        XCTAssertEqual(try logical.scene().bounds.size, .init(width: 75, height: 150))
    }

    func testMarkerReferencePercentagesUseTheReferencingViewportOrViewBox() async throws {
        func scene(_ viewportReference: String, _ viewBoxReference: String) throws -> SVGScene {
            let xml = """
            <svg width="160" height="100">
              <svg x="8" y="4" width="100" height="60">
                <marker id="m" markerUnits="userSpaceOnUse" markerWidth="20" markerHeight="16" \(viewportReference)>
                  <rect width="50%" height="50%" fill="blue"/>
                </marker>
                <marker id="v" markerUnits="strokeWidth" markerWidth="16" markerHeight="12"
                        viewBox="0 0 8 6" \(viewBoxReference)>
                  <rect width="50%" height="50%" fill="green"/>
                </marker>
                <path d="M35 20H55" marker-start="url(#m)"/>
                <path d="M65 40H85" stroke-width="2" marker-start="url(#v)"/>
              </svg>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "marker-reference.svg", limits: SVGLimits()).scene()
        }
        let actual = try scene(#"refX="10%" refY="10%""#, #"refX="25%" refY="50%""#)
        let explicit = try scene(#"refX="10" refY="6""#, #"refX="2" refY="3""#)
        let system = try renderSystemSVG(actual, width: 160, height: 100)
        XCTAssertTrue(try system == renderSystemSVG(explicit, width: 160, height: 100))
        let metal = try await renderSVG(SVGMVGDocument(scene: actual))
        let expectedMetal = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == expectedMetal)
        for pixels in [system, metal] {
            let blue = (22 * 160 + 37) * 4
            let green = (36 * 160 + 70) * 4
            XCTAssertEqual(Array(pixels[blue..<(blue + 4)]), [0, 0, 255, 255])
            XCTAssertEqual(Array(pixels[green..<(green + 4)]), [0, 128, 0, 255])
        }
    }

    func testHarfBuzzSynthesizesBoldForTheItalicFaceThatCoversEachGlyph() throws {
        let font = try XCTUnwrap(Bundle.module.url(forResource: "FontSelection", withExtension: "ttc",
                                                   subdirectory: "Fixtures"))
        let fonts = try HarfBuzzFonts(files: [font])
        func shape(_ text: String, face: String?, weight: Double) throws -> TextBlob {
            let input = try TextIndexMap(text).range(0..<text.utf8.count, in: .utf8)
            return try fonts.shape(input, request: FontRequest(
                descriptor: .init(families: ["GC Coverage Fixture"], face: face, weight: weight),
                size: 64, style: .italic, language: nil, script: nil, features: FontFeatures([:]),
                orientation: .horizontal))
        }
        let synthetic = try shape("AB", face: nil, weight: 700)
        XCTAssertEqual(synthetic.runs.count, 2)
        for (index, name) in ["GCCoverage-FirstItalic", "GCCoverage-SecondItalic"].enumerated() {
            let character = index == 0 ? "A" : "B"
            let explicit = try shape(character, face: name, weight: 700)
            let baseRun = try XCTUnwrap(explicit.runs.first)
            let boldRun = try XCTUnwrap(synthetic.runs.dropFirst(index).first)
            let base = try XCTUnwrap(baseRun.glyphs.first)
            let bold = try XCTUnwrap(boldRun.glyphs.first)
            XCTAssertEqual(bold.id, base.id, character)
            XCTAssertEqual(bold.advance, base.advance, character)
            XCTAssertTrue(fonts.fonts.contains(baseRun.font), name)
            XCTAssertFalse(fonts.fonts.contains(boldRun.font), character)
            let basePath = try XCTUnwrap(explicit.fonts.outline(base.id, in: baseRun.font))
            let boldPath = try XCTUnwrap(synthetic.fonts.outline(bold.id, in: boldRun.font))
            XCTAssertGreaterThan(try PathMeasure(boldPath, tolerance: 0.001).bounds.size.width,
                                 try PathMeasure(basePath, tolerance: 0.001).bounds.size.width, character)
        }
    }

    func testHarfBuzzMatchesStandaloneNotoRegionalFamilies() async throws {
        let font = try XCTUnwrap(Bundle.module.url(forResource: "FontSelection", withExtension: "ttc",
                                                   subdirectory: "Fixtures"))
        let provider = try SVGHarfBuzzProvider(fontFiles: [font])
        let cases = [
            ("", "漢カー", "Noto Sans JP"),
            (#"xml:lang="ja-JP""#, "漢カー", "Noto Sans JP"),
            (#"xml:lang="und-Jpan""#, "漢", "Noto Sans JP"),
            (#"xml:lang="zh-Hant""#, "漢", "Noto Sans TC"),
            ("", "漢", "Noto Sans SC"),
            (#"xml:lang="ja" font-family="Noto Sans SC""#, "漢カー", "Noto Sans SC"),
        ]
        func scene(explicit: Bool) throws -> SVGScene {
            let samples = cases.enumerated().map { index, entry in
                let (style, label, family) = entry
                let selection = explicit ? "font-family=\"\(family)\"" : style
                return "<text x=\"10\" y=\"\(25 + index * 30)\" \(selection)>\(label)</text>"
            }.joined()
            let xml = "<svg width=\"100\" height=\"185\" font-size=\"24\" font-family=\"Missing\">\(samples)</svg>"
            return try SVGDocument(data: Data(xml.utf8), source: "regional-fonts.svg", limits: SVGLimits())
                .scene(text: provider)
        }
        let actual = try scene(explicit: false)
        let expected = try scene(explicit: true)
        let system = try renderSystemSVG(actual, width: 100, height: 185)
        XCTAssertTrue(try system == renderSystemSVG(expected, width: 100, height: 185))
        let metal = try await renderSVG(SVGMVGDocument(scene: actual))
        let metalControl = try await renderSVG(SVGMVGDocument(scene: expected))
        XCTAssertTrue(metal == metalControl)
        XCTAssertTrue(stride(from: 3, to: system.count, by: 4).contains { system[$0] == 255 })
        XCTAssertTrue(stride(from: 3, to: metal.count, by: 4).contains { metal[$0] == 255 })
    }

    func testInlineTextOpacityCompositesOnceAcrossPositionedChunks() async throws {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "BaselineMetrics", withExtension: "ttf",
                                                   subdirectory: "Fixtures"))
        XCTAssertTrue(CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil))
        defer { CTFontManagerUnregisterFontsForURL(file as CFURL, .process, nil) }
        let providers: [any SVGTextProvider] = [SVGCoreTextProvider(), try SVGHarfBuzzProvider(fontFiles: [file])]
        let cases = [
            (#"<text y="52"><tspan x="20 20" opacity=".5">AA</tspan></text>"#,
             #"<g opacity=".5"><text x="20 20" y="52">AA</text></g>"#),
            (#"<text><textPath path="M20 52H120" opacity=".5">A<tspan x="0">A</tspan></textPath></text>"#,
             #"<g opacity=".5"><text><textPath path="M20 52H120">A<tspan x="0">A</tspan></textPath></text></g>"#),
            (#"<text y="52"><tspan x="20" opacity=".5">A<tspan x="64">A</tspan></tspan></text>"#,
             #"<g opacity=".5"><text x="20 64" y="52">AA</text></g>"#),
            (#"<text y="52"><tspan x="20" opacity=".5">A<tspan x="64" opacity=".5">A</tspan></tspan></text>"#,
             #"<g opacity=".5"><text x="20" y="52">A</text><text x="64" y="52" opacity=".5">A</text></g>"#),
        ]
        let width = 160, height = 80
        for provider in providers {
            func scene(_ body: String, white: Bool = false) throws -> SVGScene {
                let background = white ? #"<rect width="160" height="80" fill="white"/>"# : ""
                let xml = """
                <svg width="\(width)" height="\(height)" font-family="GC Baseline Test" font-size="40">
                    \(background)\(body)<text x="110" y="52">A</text>
                </svg>
                """
                return try SVGDocument(data: Data(xml.utf8), source: "text-opacity.svg", limits: SVGLimits())
                    .scene(text: provider)
            }
            for (body, control) in cases {
                let actual = try scene(body)
                let expected = try scene(control)
                let white = try scene(body, white: true)
                let system = try renderSystemSVG(actual, width: width, height: height)
                let metal = try await renderSVG(SVGMVGDocument(scene: actual))
                XCTAssertTrue(try system == renderSystemSVG(expected, width: width, height: height), body)
                let expectedMetal = try await renderSVG(SVGMVGDocument(scene: expected))
                XCTAssertTrue(metal == expectedMetal, body)
                let systemWhite = try renderSystemSVG(white, width: width, height: height)
                let metalWhite = try await renderSVG(SVGMVGDocument(scene: white))
                for (rgba, matte) in [(system, systemWhite), (metal, metalWhite)] {
                    let mark = try XCTUnwrap((0..<height).flatMap { y in
                        (0..<100).map { x in (y * width + x) * 4 }
                    }.max(by: { rgba[$0 + 3] < rgba[$1 + 3] }))
                    XCTAssertTrue((127...128).contains(rgba[mark + 3]), body)
                    XCTAssertTrue((127...128).contains(matte[mark]), body)
                    XCTAssertEqual(rgba[3], 0)
                    XCTAssertEqual(matte[3], 255)
                }
            }
        }
    }

    func testOpenTypeBASEMatchesExplicitHorizontalAndVerticalPositions() async throws {
        let font = try XCTUnwrap(Bundle.module.url(forResource: "BaselineMetrics", withExtension: "ttf",
                                                   subdirectory: "Fixtures"))
        XCTAssertTrue(CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil))
        defer { CTFontManagerUnregisterFontsForURL(font as CFURL, .process, nil) }
        let providers: [any SVGTextProvider] = [SVGCoreTextProvider(), try SVGHarfBuzzProvider(fontFiles: [font])]
        let cases = [
            ("horizontal-tb", "A", "hanging", 120.0, 88.0),
            ("vertical-rl", "水", "ideographic", 135, 60),
            ("vertical-lr", "水", "ideographic", 135, 60),
            ("vertical-lr", "水", "text-before-edge", 105, 60),
            ("vertical-rl", "A", "hanging", 101.6, 60),
            ("vertical-lr", "A", "middle", 110, 60),
        ]
        for provider in providers {
            func scene(_ mode: String, _ label: String, _ baseline: String, _ x: Double, _ y: Double) throws -> SVGScene {
                let xml = """
                <svg width="200" height="180"><text x="\(x)" y="\(y)" writing-mode="\(mode)"
                  font-family="GC Baseline Test" font-size="40" alignment-baseline="\(baseline)">\(label)</text></svg>
                """
                return try SVGDocument(data: Data(xml.utf8), source: "base.svg", limits: SVGLimits()).scene(text: provider)
            }
            for (mode, label, baseline, x, y) in cases {
                let actual = try scene(mode, label, baseline, 120, 60)
                let reference = try scene(mode, label, label == "水" ? "central" : "alphabetic", x, y)
                let system = try renderSystemSVG(actual, width: 200, height: 180)
                let systemReference = try renderSystemSVG(reference, width: 200, height: 180)
                let metal = try await renderSVG(SVGMVGDocument(scene: actual))
                let metalReference = try await renderSVG(SVGMVGDocument(scene: reference))
                XCTAssertTrue(system == systemReference, "\(mode) \(label) \(baseline)")
                XCTAssertTrue(metal == metalReference, "\(mode) \(label) \(baseline)")
                XCTAssertTrue(stride(from: 3, to: system.count, by: 4).contains { system[$0] == 255 })
                XCTAssertTrue(stride(from: 3, to: metal.count, by: 4).contains { metal[$0] == 255 })
            }
        }
    }

    func testDominantScriptKeepsOneBASEScriptAcrossMixedRuns() async throws {
        let font = try XCTUnwrap(Bundle.module.url(forResource: "BaselineMetrics", withExtension: "ttf",
                                                   subdirectory: "Fixtures"))
        XCTAssertTrue(CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil))
        defer { CTFontManagerUnregisterFontsForURL(font as CFURL, .process, nil) }
        let providers: [any SVGTextProvider] = [SVGCoreTextProvider(), try SVGHarfBuzzProvider(fontFiles: [font])]
        // The fixture's Han row defaults to -160 units/em and the Latin row to 0.
        let cases = [
            (#"<text x="20 65 115" y="60" dominant-baseline="use-script">水A水</text>"#,
             #"<text x="20 65 115" y="53.6">水A水</text>"#),
            (#"<text x="20 65 115" y="60" dominant-baseline="use-script">A水A</text>"#,
             #"<text x="20 65 115" y="60">A水A</text>"#),
            (#"<text x="20" y="60" dominant-baseline="use-script">水<tspan x="65" font-size="60" dominant-baseline="reset-size">A</tspan><tspan x="115" font-size="60" dominant-baseline="no-change">水</tspan></text>"#,
             #"<text x="20" y="53.6">水<tspan x="65" y="50.4" font-size="60">A</tspan><tspan x="115" y="53.6" font-size="60">水</tspan></text>"#),
            (#"<text x="20" y="60" dominant-baseline="use-script">水<tspan x="65" dominant-baseline="use-script">A</tspan><tspan x="115">水</tspan></text>"#,
             #"<text x="20" y="53.6">水<tspan x="65" y="60">A</tspan><tspan x="115" y="53.6">水</tspan></text>"#),
            (##"<defs><path id="guide" d="M20 60H200"/></defs><text dominant-baseline="use-script"><textPath href="#guide" x="0 45 95">水A水</textPath></text>"##,
             ##"<defs><path id="guide" d="M20 53.6H200"/></defs><text><textPath href="#guide" x="0 45 95">水A水</textPath></text>"##),
            (#"<text x="120" y="20 65 110" writing-mode="vertical-rl" dominant-baseline="use-script">水A水</text>"#,
             #"<g writing-mode="vertical-rl"><text x="135" y="20" alignment-baseline="central">水</text><text x="127" y="65" alignment-baseline="alphabetic">A</text><text x="135" y="110" alignment-baseline="central">水</text></g>"#),
            (#"<text writing-mode="vertical-rl" dominant-baseline="use-script"><tspan font-size="0">ไทยไทย</tspan><tspan x="120" y="60">A</tspan></text>"#,
             #"<text x="129.2" y="60" writing-mode="vertical-rl" alignment-baseline="alphabetic">A</text>"#),
        ]
        for provider in providers {
            func scene(_ body: String) throws -> SVGScene {
                let xml = """
                <svg width="200" height="180" font-family="GC Baseline Test" font-size="40">\(body)</svg>
                """
                return try SVGDocument(data: Data(xml.utf8), source: "dominant-script.svg", limits: SVGLimits())
                    .scene(text: provider)
            }
            for (body, explicit) in cases {
                let actual = try scene(body)
                let control = try scene(explicit)
                let system = try renderSystemSVG(actual, width: 200, height: 180)
                let metal = try await renderSVG(SVGMVGDocument(scene: actual))
                XCTAssertTrue(try renderSystemSVG(control, width: 200, height: 180) == system, body)
                let expectedMetal = try await renderSVG(SVGMVGDocument(scene: control))
                XCTAssertTrue(expectedMetal == metal, body)
                XCTAssertTrue(stride(from: 3, to: system.count, by: 4).contains { system[$0] == 255 })
                XCTAssertTrue(stride(from: 3, to: metal.count, by: 4).contains { metal[$0] == 255 })
            }
        }
    }

    func testLegacyVerticalRotatedTextLengthMatchesExplicitTransform() async throws {
        let font = try XCTUnwrap(Bundle.module.url(forResource: "BaselineMetrics", withExtension: "ttf",
                                                   subdirectory: "Fixtures"))
        XCTAssertTrue(CTFontManagerRegisterFontsForURL(font as CFURL, .process, nil))
        defer { CTFontManagerUnregisterFontsForURL(font as CFURL, .process, nil) }
        let providers: [any SVGTextProvider] = [SVGCoreTextProvider(), try SVGHarfBuzzProvider(fontFiles: [font])]
        for provider in providers {
            func scene(_ attributes: String) throws -> SVGScene {
                let xml = """
                <svg width="200" height="180"><text font-family="GC Baseline Test"
                  font-size="40" \(attributes)>A</text></svg>
                """
                return try SVGDocument(data: Data(xml.utf8), source: "vertical-length.svg", limits: SVGLimits())
                    .scene(text: provider)
            }
            // The synthetic A advances 600/1000 em, so 48 user units at
            // size 40 exactly double the page y axis after glyph rotation.
            let reference = try scene(#"transform="translate(120 60) scale(1 2) rotate(45)""#)
            let systemReference = try renderSystemSVG(reference, width: 200, height: 180)
            let metalReference = try await renderSVG(SVGMVGDocument(scene: reference))
            for mode in ["tb", "tb-rl"] {
                let actual = try scene("""
                x="120" y="60" alignment-baseline="alphabetic" writing-mode="\(mode)"
                rotate="-45" textLength="48" lengthAdjust="spacingAndGlyphs"
                """)
                let system = try renderSystemSVG(actual, width: 200, height: 180)
                XCTAssertTrue(system == systemReference, mode)
                let metal = try await renderSVG(SVGMVGDocument(scene: actual))
                XCTAssertTrue(metal == metalReference, mode)
            }
            XCTAssertTrue(stride(from: 3, to: systemReference.count, by: 4).contains { systemReference[$0] == 255 })
            XCTAssertTrue(stride(from: 3, to: metalReference.count, by: 4).contains { metalReference[$0] == 255 })
        }
    }

    func testPathTextShiftAndRotationAcrossClosedSeamMatchAnUnwrappedGuide() async throws {
        func scene(guide: String, offset: Int, method: String) throws -> SVGScene {
            let xml = """
            <svg width="220" height="200">
              <text font-family="Helvetica" font-size="22" rotate="25"><textPath path="\(guide)"
                startOffset="\(offset)" method="\(method)" baseline-shift="8">A<tspan rotate="-30"
                baseline-shift="-3" fill="green">B</tspan>C</textPath></text>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "seam.svg", limits: SVGLimits())
                .scene(text: SVGCoreTextProvider())
        }

        for method in ["align", "stretch"] {
            let closed = try scene(guide: "M60 80H180V180H40V80Z", offset: -14, method: method)
            let open = try scene(guide: "M40 80H180", offset: 6, method: method)
            let system = try renderSystemSVG(closed, width: 220, height: 200)
            let systemReference = try renderSystemSVG(open, width: 220, height: 200)
            let metal = try await renderSVG(SVGMVGDocument(scene: closed))
            let metalReference = try await renderSVG(SVGMVGDocument(scene: open))
            XCTAssertTrue(system == systemReference, method)
            XCTAssertTrue(metal == metalReference, method)
            for pixels in [system, metal] {
                XCTAssertEqual(pixels[3], 0)
                XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] == 255 })
            }
        }
    }

    func testUseContextPaintRetainsHostGradientAndConsumerOpacity() async throws {
        let xml = """
        <svg width="64" height="48">
          <defs>
            <linearGradient id="g"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient>
            <g id="pair">
              <rect width="16" height="16" fill="context-fill" stroke="none"/>
              <rect width="16" height="16" transform="translate(16)" fill="context-fill" stroke="none"/>
            </g>
            <rect id="swatch" width="16" height="16" fill="context-stroke" stroke="none"/>
            <use id="nested" href="#swatch" stroke="context-fill"/>
          </defs>
          <use href="#pair" x="8" y="4" fill="url(#g)" fill-opacity=".5"/>
          <use href="#nested" x="8" y="26" fill="blue" fill-opacity=".5"/>
        </svg>
        """
        let document = try SVGDocument(data: Data(xml.utf8), source: "use-context.svg", limits: SVGLimits())
        let scene = try document.scene()
        let system = try renderSystemSVG(scene, width: 64, height: 48)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        let left = (10 * 64 + 23) * 4
        let right = (10 * 64 + 24) * 4
        let solid = (32 * 64 + 16) * 4
        for pixels in [system, metal] {
            XCTAssertEqual(Int(pixels[left + 3]), 128, accuracy: 1)
            XCTAssertEqual(Int(pixels[right + 3]), 128, accuracy: 1)
            XCTAssertEqual(Int(pixels[left]), 66, accuracy: 2)
            XCTAssertEqual(Int(pixels[right]), 62, accuracy: 2)
            XCTAssertEqual(Int(pixels[solid]), 0)
            XCTAssertEqual(Int(pixels[solid + 2]), 128, accuracy: 1)
            XCTAssertEqual(Int(pixels[solid + 3]), 128, accuracy: 1)
        }
    }

    func testSVGDecorationLonghands() async throws {
        let data = Data("""
        <svg width="192" height="144"><text x="12" y="50" font-size="28"
          style="text-decoration-line:underline; text-decoration-style:wavy; text-decoration-color:red;
                 text-decoration-thickness:2px; text-underline-offset:12px">SwiftMVG</text></svg>
        """.utf8)
        let doc = try viewport(data)
        let p = try await renderSVG(doc)
        XCTAssertGreaterThan((12..<120).filter { p[(61 * 192 + $0) * 4] > 100 }.count, 10)
        XCTAssertGreaterThan((12..<120).filter { p[(63 * 192 + $0) * 4] > 100 }.count, 10)
    }

    func testTigerDocument() async throws {
        guard let file = ProcessInfo.processInfo.environment["MVG_TIGER"] else { throw XCTSkip("Set MVG_TIGER") }
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        let doc = try viewport(data, viewport: .init(width: 990, height: 1020))
        let output = try await renderSVG(doc)
        let reference = Tiger()
        let parser = XMLParser(data: data)
        parser.delegate = reference
        XCTAssertTrue(parser.parse())
        XCTAssertEqual(reference.count, 301)
        let texture = try VectorRenderer().render(reference.scene, width: 990, height: 1020)
        let expected = imageBytes(texture)
        var difference = 0, painted = 0
        for i in output.indices {
            difference += abs(Int(output[i]) - Int(expected[i]))
            if i % 4 == 3, output[i] > 0 { painted += 1 }
        }
        let mae = Double(difference) / Double(output.count)
        print("SVG tiger painted", painted, "mean absolute channel error", mae)
        XCTAssertGreaterThan(painted, 600_000)
        XCTAssertLessThan(mae, 1)
    }

    func testViewportPrecisionAndAlignment() async throws {
        let data = Data("""
        <svg viewBox="1000000000 0 10 10"><path fill="#f00" d="M1000000002 2h6v6h-6z"/></svg>
        """.utf8)
        let doc = try viewport(data, viewport: .init(width: 100, height: 80))
        XCTAssertEqual(doc.pageCount, 1)
        do { _ = try await doc.page(at: 1); XCTFail("invalid page") } catch MVGError.invalidResource {}
        let bytes = try await renderSVG(doc)
        XCTAssertEqual(bytes[(40 * 100 + 25) * 4 + 3], 0)
        XCTAssertEqual(bytes[(40 * 100 + 26) * 4], 255)
        XCTAssertEqual(bytes[(40 * 100 + 74) * 4 + 3], 0)
    }

    func testStylesClippingAndGroupOpacity() async throws {
        let doc = try document("""
        <style>rect { fill: blue } .cell {fill: red} #box { fill: currentColor }</style>
        <defs><clipPath id="crop"><circle cx="40" cy="40" r="28"/></clipPath>
        <rect id="box" class="cell" width="60%" height="80" fill="white"/></defs>
        <g opacity=".5" clip-path="url(#crop)" color="#00ff00">
        <use xlink:href="#box"/><use href="#box" x="20"/>
        </g><rect x="80" width="10" height="20" class="cell" style="fill:yellow"/>
        """)
        let bytes = try await renderSVG(doc)
        let center = (40 * 100 + 40) * 4
        XCTAssertEqual(bytes[center], 0)
        XCTAssertEqual(Int(bytes[center + 1]), 128, accuracy: 1)
        XCTAssertEqual(Int(bytes[center + 3]), 128, accuracy: 1)
        XCTAssertEqual(bytes[3], 0)
        XCTAssertEqual(bytes[(10 * 100 + 85) * 4], 255)
        XCTAssertEqual(bytes[(10 * 100 + 85) * 4 + 1], 255)
    }

    func testMasksOnHorizontalAndVerticalStrokes() async throws {
        let xml = """
        <svg width="100" height="80">
          <mask id="box"><rect width="100" height="80" fill="white"/></mask>
          <mask id="empty" maskUnits="userSpaceOnUse" width="0"><rect width="100" height="80" fill="white"/></mask>
          <mask id="user" maskUnits="userSpaceOnUse" x="25" y="46" width="55" height="24">
            <rect x="32" y="40" width="50" height="40" fill="white"/>
          </mask>
          <line x2="100" y1="12" y2="12" stroke="lime" stroke-width="6" mask="url(#box)"/>
          <line x1="18" x2="18" y1="18" y2="35" stroke="lime" stroke-width="6" mask="url(#box)"/>
          <rect x="54" y="8" width="10" height="10" fill="lime" mask="url(#empty)"/>
          <line x1="15" x2="95" y1="55" y2="55" stroke="lime" stroke-width="6" mask="url(#user)"/>
          <line x1="60" x2="60" y1="42" y2="77" stroke="lime" stroke-width="6" mask="url(#user)"/>
          <rect x="90" y="5" width="6" height="6" fill="red"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "line-masks.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let document = try SVGMVGDocument(scene: scene)
        let metal = try await renderSVG(document)
        let empty: [UInt8] = [0, 0, 0, 0]
        let green: [UInt8] = [0, 255, 0, 255]
        let red: [UInt8] = [255, 0, 0, 255]
        for (x, y, expected) in [(23, 12, empty), (18, 24, empty), (57, 12, empty), (92, 8, red),
                                 (29, 55, empty), (35, 55, green), (78, 55, green), (81, 55, empty),
                                 (60, 44, empty), (60, 65, green), (60, 72, empty)] {
            let pixel = (y * 100 + x) * 4
            XCTAssertEqual(Array(system[pixel..<pixel + 4]), expected, "system (\(x), \(y))")
            XCTAssertEqual(Array(metal[pixel..<pixel + 4]), expected, "Metal (\(x), \(y))")
        }
        let tile = PixelRect(x: 28, y: 45, width: 55, height: 28)
        let partial = try await renderSVG(document, tile: tile)
        let cropped = (45..<73).flatMap { y in Array(metal[(y * 100 + 28) * 4..<(y * 100 + 83) * 4]) }
        XCTAssertEqual(partial, cropped)
    }

    func testInvalidMaskValuesAndCyclesPreserveIndependentContent() async throws {
        let xml = """
        <svg width="100" height="80">
          <mask id="a" mask-type="alpha" mask="url(#b)">
            <rect width="100" height="80" fill="black" fill-opacity=".5"/>
          </mask>
          <mask id="b" mask-type="alpha" mask="url(#a)">
            <rect width="100" height="80" fill="black" fill-opacity=".5"/>
          </mask>
          <mask id="child" mask-type="alpha">
            <rect x="5" y="30" width="8" height="10" fill="black" fill-opacity=".5" mask="url(#child)"/>
            <rect x="13" y="30" width="8" height="10" fill="black"/>
          </mask>
          <mask id="self" mask-type="alpha" mask="url(#self)">
            <rect width="100" height="80" fill="black" fill-opacity=".5"/>
          </mask>
          <mask id="child-a" mask-type="alpha">
            <rect width="100" height="80" fill="black" fill-opacity=".5" mask="url(#child-b)"/>
          </mask>
          <mask id="child-b" mask-type="alpha">
            <rect width="100" height="80" fill="black" fill-opacity=".5" mask="url(#child-a)"/>
          </mask>
          <mask id="default" mask-type="invalid"><rect width="100" height="80" fill="black"/></mask>
          <mask id="cascade" mask-type="alpha" style="mask-type: invalid">
            <rect width="100" height="80" fill="black" fill-opacity=".5"/>
          </mask>
          <mask id="variable" style="mask-type: alpha; --mode: invalid; mask-type: var(--mode)">
            <rect width="100" height="80" fill="black"/>
          </mask>
          <rect x="5" y="8" width="16" height="12" fill="lime" mask="url(#a)"/>
          <rect x="26" y="8" width="16" height="12" fill="lime" mask="url(#b)"/>
          <rect x="48" y="8" width="16" height="12" fill="lime" mask="url(#missing)"/>
          <rect x="68" y="8" width="16" height="12" fill="lime" mask="url(#frame)"/>
          <rect x="5" y="30" width="16" height="10" fill="lime" mask="url(#child)"/>
          <rect x="26" y="30" width="16" height="10" fill="lime" mask="url(#default)"/>
          <rect x="48" y="30" width="16" height="10" fill="lime" mask="url(#cascade)"/>
          <rect x="68" y="30" width="16" height="10" fill="lime" mask="url(#variable)"/>
          <rect x="5" y="48" width="16" height="10" fill="lime" mask="url(#self)"/>
          <rect x="26" y="48" width="16" height="10" fill="lime" mask="url(#child-a)"/>
          <rect x="48" y="48" width="16" height="10" fill="lime" mask="url(#child-b)"/>
          <rect id="frame" x="90" y="4" width="8" height="70" fill="lime"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "mask-recovery.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let doc = try SVGMVGDocument(scene: scene)
        let metal = try await renderSVG(doc)
        for (x, y, alpha) in [(10, 14, 64), (34, 14, 64), (54, 14, 0), (72, 14, 0),
                              (9, 35, 128), (17, 35, 255), (34, 35, 0), (54, 35, 128), (72, 35, 0),
                              (10, 53, 128), (34, 53, 64), (54, 53, 64), (94, 70, 255)] {
            let offset = (y * 100 + x) * 4
            for (channel, expected) in [0, alpha, 0, alpha].enumerated() {
                XCTAssertEqual(Int(system[offset + channel]), expected, accuracy: 1, "system (\(x), \(y))")
                XCTAssertEqual(Int(metal[offset + channel]), expected, accuracy: 1, "Metal (\(x), \(y))")
            }
        }
    }

    func testGradientsAndTiles() async throws {
        let doc = try document("""
        <defs>
        <linearGradient id="a"><stop stop-color="red"/><stop offset="100%" stop-color="blue"/></linearGradient>
        <radialGradient id="b"><stop stop-color="white"/><stop offset="1" stop-color="black"/></radialGradient>
        </defs><rect width="100%" height="40" fill="url(#a)"/>
        <rect y="40" width="100" height="40" fill="url(#b)"/>
        """)
        let full = try await renderSVG(doc)
        XCTAssertGreaterThan(full[(20 * 100 + 5) * 4], 220)
        XCTAssertGreaterThan(full[(20 * 100 + 95) * 4 + 2], 220)
        XCTAssertGreaterThan(full[(60 * 100 + 50) * 4], 220)
        XCTAssertLessThan(full[(60 * 100 + 5) * 4], 45)
        let tile = try await renderSVG(doc, tile: .init(x: 20, y: 10, width: 60, height: 60))
        var maxError = 0
        for i in tile.indices {
            let index = (i / 240 + 10) * 400 + 80 + i % 240
            maxError = max(maxError, abs(Int(full[index]) - Int(tile[i])))
        }
        XCTAssertLessThanOrEqual(maxError, 1)
    }

    func testPathsAndText() async throws {
        let doc = try document("""
        <g transform="translate(5,5) scale(2)" fill="blue">
          <path d="M0 5A5 5 0 1 1 10 5Z"/><ellipse cx="18" cy="5" rx="4" ry="3"/>
          <polygon points="25,0 35,0 30,10"/>
          <polyline points="38,1 39,9 43,3" stroke="red" fill="none"/>
        </g>
        <line x1="1" y1="30" x2="99" y2="30" stroke="red" stroke-width="2"/>
        <text x="50" y="60" font-size="18" text-anchor="middle" text-decoration="underline">图 MVG</text>
        """)
        let bytes = try await renderSVG(doc)
        XCTAssertEqual(bytes[(15 * 100 + 41) * 4 + 2], 255)
        XCTAssertEqual(bytes[(30 * 100 + 50) * 4], 255)
        XCTAssertGreaterThan(stride(from: 40 * 400 + 3, to: bytes.count, by: 4).filter { bytes[$0] > 0 }.count, 100)
    }

    func testFixedPageWithEmbeddedImageAndSymbols() async throws {
        let payload = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(payload, "public.png" as CFString, 1, nil))
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8,
            bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        CGImageDestinationAddImage(dest, try XCTUnwrap(bitmap.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let doc = try document("""
        <image width="80" height="40" href="data:image/png;base64,\(payload.base64EncodedString())"/>
        <symbol id="cell" viewBox="0 0 20 10"><rect width="100%" height="100%" fill="currentColor"/></symbol>
        <use href="#cell" x="10" y="45" width="40" height="20" color="green"/>
        <use href="#cell" x="50" y="45" width="40" height="20" color="blue"/>
        """)
        let bytes = try await renderSVG(doc)
        XCTAssertEqual(bytes[(15 * 100 + 10) * 4 + 3], 0)
        XCTAssertEqual(bytes[(15 * 100 + 35) * 4], 255)
        XCTAssertEqual(bytes[(55 * 100 + 30) * 4 + 1], 128)
        XCTAssertEqual(bytes[(55 * 100 + 70) * 4 + 2], 255)
    }

    func testFilterImageClipsWithoutResizingSource() async throws {
        let source = """
        <svg width="32" height="16">
          <rect width="16" height="16" fill="red"/>
          <rect x="16" width="16" height="16" fill="blue"/>
        </svg>
        """
        let payload = Data(source.utf8).base64EncodedString()
        let xml = """
        <svg width="64" height="32">
          <filter id="f" filterUnits="userSpaceOnUse" x="16" y="0" width="32" height="16">
            <feImage x="0" y="0" width="32" height="16" preserveAspectRatio="none"
                     href="data:image/svg+xml;base64,\(payload)"/>
          </filter>
          <rect width="64" height="32" fill="green" filter="url(#f)"/>
        </svg>
        """
        let document = try SVGDocument(data: Data(xml.utf8), source: "fixture.svg", limits: SVGLimits())
        let scene = try document.scene()
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8,
            bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 32)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(scene, in: ctx)
        ctx.flush()
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        let samples: [(x: Int, rgba: [UInt8])] = [(8, [0, 0, 0, 0]), (20, [0, 0, 255, 255]), (40, [0, 0, 0, 0])]
        try withExtendedLifetime(ctx) {
            let system = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for (x, expected) in samples {
                let offset = (8 * 64 + x) * 4
                XCTAssertEqual(Array(UnsafeBufferPointer(start: system + offset, count: 4)), expected)
                XCTAssertEqual(Array(metal[offset..<(offset + 4)]), expected)
            }
        }
    }

    func testLightingAlphaNormalAndPrimitiveClipping() async throws {
        let xml = """
        <svg width="96" height="32">
          <filter id="diffuse" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB"
                  lighting-color="red" x="0" y="0" width="32" height="32">
            <feDiffuseLighting in="SourceAlpha" diffuseConstant=".5" kernelUnitLength=".5 2"
                               x="4" y="4" width="24" height="24">
              <feDistantLight elevation="90"/>
            </feDiffuseLighting>
          </filter>
          <filter id="specular" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB"
                  x="32" y="0" width="32" height="32">
            <feSpecularLighting specularConstant=".5" specularExponent="4" lighting-color="blue">
              <feDistantLight elevation="90"/>
            </feSpecularLighting>
          </filter>
          <filter id="wideColor" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB"
                  x="64" y="0" width="32" height="32">
            <feDiffuseLighting diffuseConstant=".5" lighting-color="color(display-p3 1 0 0)">
              <feDistantLight elevation="90"/>
            </feDiffuseLighting>
          </filter>
          <rect width="32" height="32" fill="green" fill-opacity=".25" filter="url(#diffuse)"/>
          <rect x="32" width="32" height="32" fill="green" fill-opacity=".25" filter="url(#specular)"/>
          <rect x="64" width="32" height="32" filter="url(#wideColor)"/>
        </svg>
        """
        let document = try SVGDocument(data: Data(xml.utf8), source: "lighting.svg", limits: SVGLimits())
        let scene = try document.scene()
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 96, height: 32, bitsPerComponent: 8,
            bytesPerRow: 384, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 32)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(scene, in: ctx)
        ctx.flush()
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        let samples: [(x: Int, rgba: [Int])] = [
            (2, [0, 0, 0, 0]), (16, [128, 0, 0, 255]), (48, [0, 0, 128, 128]), (80, [139, 0, 0, 255])
        ]
        try withExtendedLifetime(ctx) {
            let system = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for (x, expected) in samples {
                let offset = (16 * 96 + x) * 4
                for i in 0..<4 {
                    XCTAssertEqual(Int(system[offset + i]), expected[i], accuracy: 1)
                    XCTAssertEqual(Int(metal[offset + i]), expected[i], accuracy: 1)
                }
            }
        }
    }

    private func assertEquivalentLighting(width: Int, height: Int, implicit: String, explicit: String) async throws {
        func scene(primitive: String) throws -> SVGScene {
            let xml = """
            <svg width="\(width)" height="\(height)" viewBox="0 0 48 48" preserveAspectRatio="none">
              <radialGradient id="height">
                <stop offset=".5" stop-color="white"/>
                <stop offset="1" stop-color="white" stop-opacity="0"/>
              </radialGradient>
              <filter id="light" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB"
                      x="0" y="0" width="48" height="48">
                \(primitive)
              </filter>
              <rect x="4" y="4" width="40" height="40" fill="url(#height)" filter="url(#light)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "scaled-light.svg", limits: SVGLimits()).scene()
        }

        let implicitScene = try scene(primitive: implicit)
        let explicitScene = try scene(primitive: explicit)
        let implicitSystem = try renderSystemSVG(implicitScene, width: width, height: height)
        let explicitSystem = try renderSystemSVG(explicitScene, width: width, height: height)
        let implicitMetal = try await renderSVG(SVGMVGDocument(scene: implicitScene))
        let explicitMetal = try await renderSVG(SVGMVGDocument(scene: explicitScene))

        XCTAssertTrue(implicitSystem == explicitSystem, "system \(width)×\(height) \(implicit)")
        XCTAssertTrue(implicitMetal == explicitMetal, "Metal \(width)×\(height) \(implicit)")
        let peak = ((height / 2) * width + width / 2) * 4 + 3
        XCTAssertGreaterThan(implicitSystem[peak], 0)
        XCTAssertGreaterThan(implicitMetal[peak], 0)
    }

    func testInvalidSpotFocusUsesDefaultWithoutDiscardingLighting() async throws {
        let spot = #"<feSpotLight x="22" y="24" z="20" pointsAtX="25" pointsAtY="24""#
        for primitive in ["feDiffuseLighting", "feSpecularLighting"] {
            for focus in ["-10", "bad", "NaN"] {
                try await assertEquivalentLighting(
                    width: 96, height: 96,
                    implicit: #"<\#(primitive)>\#(spot) specularExponent="\#(focus)"/></\#(primitive)>"#,
                    explicit: #"<\#(primitive)>\#(spot) specularExponent="1"/></\#(primitive)>"#)
            }
        }
    }

    func testPositionalSpecularDefaultKernelUsesBothDeviceAxes() async throws {
        let lights = [
            #"<fePointLight x="24" y="24" z="20"/>"#,
            #"<feSpotLight x="22" y="24" z="20" pointsAtX="25" pointsAtY="24" limitingConeAngle="35"/>"#,
        ]
        for light in lights {
            for (width, height, units) in [(96, 192, "0.5 0.25"), (24, 48, "2 1")] {
                let start = #"<feSpecularLighting in="SourceAlpha" surfaceScale="12" specularExponent="10""#
                try await assertEquivalentLighting(
                    width: width, height: height,
                    implicit: "\(start)>\(light)</feSpecularLighting>",
                    explicit: #"\#(start) kernelUnitLength="\#(units)">\#(light)</feSpecularLighting>"#)
            }
        }
    }

    func testRasterRelativeLightingDefaultPreservesSlopeDirection() async throws {
        let distant = #"<feDistantLight azimuth="30" elevation="45"/>"#
        // Over a 48-unit viewBox, the 96 × 384 raster has pitch (0.5, 0.125).
        // Its equal-area square has pitch 0.25. Multiply the explicit height by
        // that pitch to express the same raster-relative surface in user units.
        for (width, height, units, heightScale) in [
            (96, 384, "0.5 0.125", 3), (384, 96, "0.125 0.5", 3), (96, 96, "0.5", 6),
        ] {
            for primitive in ["feDiffuseLighting", "feSpecularLighting"] {
                try await assertEquivalentLighting(
                    width: width, height: height,
                    implicit: #"<\#(primitive) surfaceScale="12">\#(distant)</\#(primitive)>"#,
                    explicit: #"<\#(primitive) surfaceScale="\#(heightScale)" kernelUnitLength="\#(units)">\#(distant)</\#(primitive)>"#)
            }
        }

        // Unit-area pixels with pitch (2, 0.5) leave the height in user units,
        // so position-dependent lighting also uses the same surface height.
        let spot = #"<feSpotLight x="22" y="24" z="20" pointsAtX="25" pointsAtY="24" limitingConeAngle="35"/>"#
        try await assertEquivalentLighting(
            width: 24, height: 96,
            implicit: #"<feDiffuseLighting surfaceScale="12">\#(spot)</feDiffuseLighting>"#,
            explicit: #"<feDiffuseLighting surfaceScale="12" kernelUnitLength="2 0.5">\#(spot)</feDiffuseLighting>"#)
    }

    func testDefaultLightingMatchesAnalyticAlphaPlane() async throws {
        func unit(_ x: Double, _ y: Double, _ z: Double) -> SIMD3<Double> {
            let length = sqrt(x * x + y * y + z * z)
            return SIMD3(x / length, y / length, z / length)
        }
        func dot(_ lhs: SIMD3<Double>, _ rhs: SIMD3<Double>) -> Double {
            lhs.x * rhs.x + lhs.y * rhs.y + lhs.z * rhs.z
        }
        let extent = 8
        let distant = #"<feDistantLight azimuth="0" elevation="45"/>"#
        let spot = #"<feSpotLight x="0" y="0" z="32" specularExponent="1"/>"#
        let vertical = #"<feDistantLight azimuth="180" elevation="90"/>"#
        let below = #"<feDistantLight azimuth="180" elevation="-90"/>"#
        let belowWrapped = #"<feDistantLight azimuth="180" elevation="270"/>"#
        for (scaleX, scaleY) in [(1.0, 1.0), (2.5, 2.5), (2.0, 0.5), (0.5, 2.0)] {
            let width = Double(extent) / scaleX, height = Double(extent) / scaleY
            let alphaPlane = (0..<extent).map { y in
                (0..<extent).map { x in
                    """
                    <rect x="\(Double(x) / scaleX)" y="\(Double(y) / scaleY)"
                          width="\(1 / scaleX)" height="\(1 / scaleY)" opacity="\(Double(32 + 8 * x + 4 * y) / 255)"/>
                    """
                }.joined(separator: "\n")
            }.joined(separator: "\n")
            let side = sqrt(1 / (scaleX * scaleY))
            for (primitive, light, heightScale) in [
                ("feDiffuseLighting", distant, 12.0),
                ("feDiffuseLighting", distant, -12.0),
                ("feSpecularLighting", distant, 12.0),
                ("feDiffuseLighting", spot, 12.0),
                ("feSpecularLighting", vertical, 12.0),
                ("feSpecularLighting", below, 12.0),
                ("feSpecularLighting", belowWrapped, 12.0),
            ] {
                let control = primitive == "feSpecularLighting" ? #" specularExponent="4""# : ""
                let xml = """
                <svg width="\(extent)" height="\(extent)" viewBox="0 0 \(width) \(height)" preserveAspectRatio="none">
                  <filter id="light" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB"
                          x="0" y="0" width="\(width)" height="\(height)">
                    <\(primitive) surfaceScale="\(heightScale)"\(control)>\(light)</\(primitive)>
                  </filter>
                  <g filter="url(#light)">\(alphaPlane)</g>
                </svg>
                """
                let scene = try SVGDocument(data: Data(xml.utf8), source: "light-plane.svg",
                                            limits: SVGLimits()).scene()
                let system = try renderSystemSVG(scene, width: extent, height: extent)
                let metal = try await renderSVG(SVGMVGDocument(scene: scene))
                // The Sobel operator gives twice the plane gradient, even at edges.
                let heightPerAlpha = heightScale * side / 255
                let normal = unit(-16 * scaleX * heightPerAlpha, -8 * scaleY * heightPerAlpha, 1)
                let diagonal = sqrt(0.5)
                for y in 0..<extent {
                    for x in 0..<extent {
                        let offset = (y * extent + x) * 4
                        let specular = primitive == "feSpecularLighting"
                        var lightVector = SIMD3(diagonal, 0, diagonal)
                        var strength = 1.0
                        if light == spot {
                            let z = Double(32 + 8 * x + 4 * y) / 255 * heightScale
                            lightVector = unit(-(Double(x) + 0.5) / scaleX, -(Double(y) + 0.5) / scaleY, 32 - z)
                            strength = lightVector.z
                        }
                        if light == vertical {
                            lightVector = SIMD3(0, 0, 1)
                        }
                        if light == below || light == belowWrapped {
                            // Light and view vectors cancel, so there is no specular direction.
                            strength = 0
                        } else if specular {
                            let halfway = unit(lightVector.x, lightVector.y, lightVector.z + 1)
                            strength *= pow(max(0, dot(normal, halfway)), 4)
                        } else {
                            strength *= max(0, dot(normal, lightVector))
                        }
                        let gray = Int((strength * 255).rounded())
                        for (backend, pixels) in [("system", system), ("Metal", metal)] {
                            let label = "\(backend) \(primitive) \(light) \(scaleX)×\(scaleY) (\(x), \(y))"
                            XCTAssertEqual(Int(pixels[offset]), gray, accuracy: 1, label)
                            XCTAssertEqual(Int(pixels[offset + 3]), specular ? gray : 255, accuracy: 1, label)
                        }
                    }
                }
            }
        }
    }

    func testBoundingBoxLightsMatchExplicitUserCoordinates() async throws {
        // The 56 × 8 object box at (16, 12) has a normalized diagonal of 40.
        // The stroke and the user-space filter region do not define this box.
        let relative = #"kernelUnitLength=".125 .25" x=".125" y=".25" width=".75" height=".5""#
        let absolute = #"kernelUnitLength="7 2" x="23" y="14" width="42" height="4""#
        let lights = [
            ("feDiffuseLighting",
             #"<fePointLight x=".25" y=".75" z=".6"/>"#,
             #"<fePointLight x="30" y="18" z="24"/>"#),
            ("feSpecularLighting",
             #"<feSpotLight x=".25" y=".75" z=".6" pointsAtX=".75" pointsAtY=".25" pointsAtZ="-.1"/>"#,
             #"<feSpotLight x="30" y="18" z="24" pointsAtX="58" pointsAtY="14" pointsAtZ="-4"/>"#),
        ]
        func scene(_ primitive: String, _ units: String, _ region: String, _ light: String) throws -> SVGScene {
            let xml = """
            <svg width="88" height="32">
              <filter id="light" filterUnits="userSpaceOnUse" primitiveUnits="\(units)"
                      x="2" y="4" width="82" height="24">
                <\(primitive) surfaceScale="3" \(region)>\(light)</\(primitive)>
              </filter>
              <rect x="16" y="12" width="56" height="8" fill="white" fill-opacity=".6"
                    stroke="black" stroke-width="2" filter="url(#light)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "box-light.svg", limits: SVGLimits()).scene()
        }
        for (primitive, boxLight, userLight) in lights {
            let box = try scene(primitive, "objectBoundingBox", relative, boxLight)
            let user = try scene(primitive, "userSpaceOnUse", absolute, userLight)
            let system = try renderSystemSVG(box, width: 88, height: 32)
            let systemControl = try renderSystemSVG(user, width: 88, height: 32)
            let metal = try await renderSVG(SVGMVGDocument(scene: box))
            let metalControl = try await renderSVG(SVGMVGDocument(scene: user))
            let inside = (16 * 88 + 40) * 4
            XCTAssertGreaterThan(system[inside], 0, primitive)
            XCTAssertGreaterThan(metal[inside], 0, primitive)
            XCTAssertEqual(system[(12 * 88 + 40) * 4 + 3], 0, primitive)
            XCTAssertEqual(metal[(12 * 88 + 40) * 4 + 3], 0, primitive)
            XCTAssertTrue(system == systemControl, "System \(primitive)")
            XCTAssertTrue(metal == metalControl, "Metal \(primitive)")
        }
    }

    func testDegenerateBoundingBoxFilterPreservesStrokes() async throws {
        func scene(horizontal: String, vertical: String) throws -> SVGScene {
            let xml = """
            <svg width="64" height="48">
              <filter id="point" filterUnits="userSpaceOnUse" primitiveUnits="objectBoundingBox"
                      x="0" y="0" width="64" height="48">
                <feDiffuseLighting><fePointLight x=".5" y=".5" z=".2"/></feDiffuseLighting>
              </filter>
              <filter id="inherited" href="#point"/>
              <filter id="empty" href="#point" width="0"/>
              <filter id="spot" filterUnits="userSpaceOnUse" primitiveUnits="objectBoundingBox"
                      x="0" y="0" width="64" height="48">
                <feSpecularLighting><feSpotLight x="16" y="16" z="2"/></feSpecularLighting>
              </filter>
              <line x1="8" x2="32" y1="12" y2="12" stroke="red" stroke-width="4" filter="\(horizontal)"/>
              <line x1="48" x2="48" y1="8" y2="40" stroke="blue" stroke-width="4" filter="\(vertical)"/>
              <line x1="8" x2="32" y1="30" y2="30" stroke="green" stroke-width="4" filter="url(#empty)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "line-light.svg", limits: SVGLimits()).scene()
        }
        let box = try scene(horizontal: "url(#inherited)", vertical: "opacity(50%) url(#spot)")
        let user = try scene(horizontal: "none", vertical: "opacity(50%)")
        let system = try renderSystemSVG(box, width: 64, height: 48)
        let systemControl = try renderSystemSVG(user, width: 64, height: 48)
        let metal = try await renderSVG(SVGMVGDocument(scene: box))
        let metalControl = try await renderSVG(SVGMVGDocument(scene: user))
        let horizontal = (12 * 64 + 20) * 4 + 3
        let vertical = (22 * 64 + 48) * 4 + 3
        let empty = (30 * 64 + 20) * 4 + 3
        for pixels in [system, metal] {
            XCTAssertEqual(pixels[horizontal], 255)
            XCTAssertEqual(Int(pixels[vertical]), 128, accuracy: 1)
            XCTAssertEqual(pixels[empty], 0)
        }
        XCTAssertTrue(system == systemControl, "System")
        XCTAssertTrue(metal == metalControl, "Metal")
    }

    func testConvolutionKernelOrientationEdgesAndAlpha() async throws {
        let sparseKernel = ([".5"] + Array(repeating: "0", count: 127) + [".5"]).joined(separator: " ")
        let operations = [
            #"order="3 1" kernelMatrix="1 0 0" edgeMode="duplicate""#,
            #"order="3 1" kernelMatrix="1 0 0" edgeMode="wrap""#,
            #"order="2 1" targetX="0" kernelMatrix="1 0" edgeMode="none""#,
            #"order="2 1" targetX="0" kernelMatrix="1 0" preserveAlpha="true""#,
            #"order="2 1" targetX="0" kernelMatrix="1 0" kernelUnitLength=".5 1""#,
            #"order="1" kernelMatrix="0" bias=".5" x="1" width="1""#,
            #"order="3" kernelMatrix="1" result="unchanged""#,
            #"order="129 1" targetX="128" kernelMatrix="\#(sparseKernel)" kernelUnitLength="1048576 1" edgeMode="wrap""#,
        ]
        let rows = operations.enumerated().map { row, attributes in
            """
            <filter id="f\(row)" filterUnits="userSpaceOnUse" color-interpolation-filters="sRGB"
                    x="0" y="\(row)" width="3" height="1">
              <feConvolveMatrix \(attributes)/>
            </filter>
            <g filter="url(#f\(row))">
              <rect y="\(row)" width="1" height="1" fill="red" fill-opacity="\(row == 3 ? ".5" : "1")"/>
              <rect x="1" y="\(row)" width="1" height="1" fill="\(row == 3 || row == 4 ? "blue" : "lime")"/>
              <rect x="2" y="\(row)" width="1" height="1" fill="blue"/>
            </g>
            """
        }.joined()
        let xml = "<svg width='8' height='8'>\(rows)</svg>"
        let doc = try SVGDocument(data: Data(xml.utf8), source: "convolution.svg", limits: SVGLimits())
        let scene = try doc.scene()
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 8)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(scene, in: ctx)
        ctx.flush()
        let renderable = try SVGMVGDocument(scene: scene)
        let metal = try await renderSVG(renderable)
        let tile = try await renderSVG(renderable, tile: .init(x: 1, y: 0, width: 2, height: 8))
        let samples: [(x: Int, y: Int, rgba: [Int])] = [
            (0, 0, [0, 255, 0, 255]), (2, 0, [0, 0, 255, 255]), (2, 1, [255, 0, 0, 255]),
            (2, 2, [0, 0, 0, 0]), (0, 3, [0, 0, 128, 128]), (0, 4, [128, 0, 128, 255]),
            (0, 5, [0, 0, 0, 0]), (1, 5, [64, 64, 64, 128]), (0, 6, [255, 0, 0, 255]),
            (1, 7, [0, 128, 128, 255])
        ]
        try withExtendedLifetime(ctx) {
            let system = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for (x, y, expected) in samples {
                let offset = (y * 8 + x) * 4
                for i in 0..<4 {
                    XCTAssertEqual(Int(system[offset + i]), expected[i], accuracy: 1, "System at \(x), \(y)")
                    XCTAssertEqual(Int(metal[offset + i]), expected[i], accuracy: 1, "Metal at \(x), \(y)")
                }
            }
        }
        for row in 0..<8 {
            XCTAssertEqual(Array(tile[(row * 8)..<(row * 8 + 8)]),
                           Array(metal[(row * 32 + 4)..<(row * 32 + 12)]))
        }
    }

    func testFilterRecoveryPreservesTheCorrectPixels() async throws {
        let xml = """
        <svg width="100" height="80">
          <filter id="flood"><feFlood flood-color="blue"/></filter>
          <filter id="blur" filterUnits="userSpaceOnUse" x="0" y="16" width="40" height="16">
            <feGaussianBlur stdDeviation="5 10 15" result="unchanged"/>
            <feOffset in="unchanged" dx="10" x="21" y="16" width="6" height="16"/>
          </filter>
          <filter id="empty" filterUnits="userSpaceOnUse" x="40" y="16" width="30" height="16">
            <feFlood width="-1" flood-color="red" result="empty"/>
            <feBlend in="empty" in2="SourceGraphic"/>
            <feOffset dx="8"/>
          </filter>
          <filter id="zero" width="0"><feFlood flood-color="red"/></filter>
          <filter id="matrix" filterUnits="invalid">
            <feColorMatrix type="invalid" values="0 0 0 0 0  0 0 0 0 0  0 0 0 0 1  0 0 0 1 0"/>
          </filter>
          <filter id="negative" color-interpolation-filters="sRGB">
            <feColorMatrix type="saturate" values="-0.5"/>
          </filter>
          <filter id="large" color-interpolation-filters="sRGB">
            <feColorMatrix type="saturate" values="99999"/>
          </filter>
          <rect x="4" y="4" width="8" height="8" fill="lime" filter="url(#flood) blur(-2) opacity(.2)"/>
          <rect x="22" y="4" width="8" height="8" fill="lime" filter="grayscale(.5) url(#missing) opacity(.5)"/>
          <rect x="40" y="4" width="8" height="8" fill="red" filter="url(#missing)"/>
          <rect x="10" y="20" width="8" height="8" fill="lime" filter="url(#blur)"/>
          <rect x="44" y="20" width="8" height="8" fill="lime" filter="url(#empty)"/>
          <rect x="4" y="40" width="8" height="8" fill="red" filter="url(#zero)"/>
          <rect x="22" y="40" width="8" height="8" fill="red" filter="url(#matrix)"/>
          <rect x="4" y="60" width="8" height="8" fill="#804020" filter="url(#negative)"/>
          <rect x="22" y="60" width="8" height="8" fill="#804020" filter="url(#large)"/>
        </svg>
        """
        let drawing = try SVGDocument(data: Data(xml.utf8), source: "filter-recovery.svg", limits: SVGLimits()).scene()
        let metal = try await renderSVG(SVGMVGDocument(scene: drawing))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8,
            bytesPerRow: 400, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 80)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(drawing, in: ctx)
        ctx.flush()
        let system = try withExtendedLifetime(ctx) {
            Array(UnsafeRawBufferPointer(start: try XCTUnwrap(ctx.data), count: metal.count))
        }
        let clear: [UInt8] = [0, 0, 0, 0], green: [UInt8] = [0, 255, 0, 255], blue: [UInt8] = [0, 0, 255, 255]
        let red: [UInt8] = [255, 0, 0, 255]
        for (x, y, color) in [(8, 8, green), (26, 8, green), (44, 8, red), (14, 24, clear), (20, 24, clear), (24, 24, green),
                              (27, 24, clear), (48, 24, clear), (54, 24, green), (64, 24, clear),
                              (8, 44, clear), (26, 44, blue), (26, 64, red)] {
            let i = (y * 100 + x) * 4
            XCTAssertEqual(Array(system[i..<i + 4]), color, "system (\(x), \(y))")
            XCTAssertEqual(Array(metal[i..<i + 4]), color, "Metal (\(x), \(y))")
        }
        // The sRGB luminance of (128, 64, 32) is 75.328. Scaling each channel's
        // distance from that gray by -0.5 yields (49, 81, 97) after rounding.
        let negativePixel = (64 * 100 + 8) * 4
        for (channel, expected) in [49, 81, 97, 255].enumerated() {
            XCTAssertEqual(Int(system[negativePixel + channel]), expected, accuracy: 1, "system channel \(channel)")
            XCTAssertEqual(Int(metal[negativePixel + channel]), expected, accuracy: 1, "Metal channel \(channel)")
        }
    }

    func testGaussianBlurInheritsCroppedInputSubregion() async throws {
        func scene(_ chain: String, source: String) throws -> SVGScene {
            let xml = """
            <svg width="96" height="64" xmlns="http://www.w3.org/2000/svg">
              <filter id="blur" filterUnits="userSpaceOnUse" x="0" y="0" width="96" height="64">\(chain)</filter>
              <rect \(source) fill="red" filter="url(#blur)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "blur-subregion.svg", limits: SVGLimits()).scene()
        }
        let source = #"x="12" y="4" width="50" height="52""#
        let crop = #"x="24" y="18" width="24" height="24""#
        let reference = try scene("<feGaussianBlur stdDeviation=\"2\" \(crop)/>", source: crop)
        let systemReference = try renderSystemSVG(reference, width: 96, height: 64)
        let metalReference = try await renderSVG(SVGMVGDocument(scene: reference))
        for chain in [
            "<feGaussianBlur stdDeviation=\"0\" \(crop)/><feGaussianBlur stdDeviation=\"2\"/>",
            """
            <feGaussianBlur stdDeviation="0" \(crop) result="crop"/>
            <feOffset in="SourceGraphic" dx="40"/>
            <feGaussianBlur in="crop" stdDeviation="2"/>
            """,
        ] {
            let output = try scene(chain, source: source)
            let system = try renderSystemSVG(output, width: 96, height: 64)
            let metal = try await renderSVG(SVGMVGDocument(scene: output))
            XCTAssertTrue(system == systemReference)
            XCTAssertTrue(metal == metalReference)
            for pixels in [system, metal] {
                XCTAssertEqual(pixels[(30 * 96 + 23) * 4 + 3], 0)
                XCTAssertTrue((151...155).contains(pixels[(30 * 96 + 24) * 4 + 3]))
                XCTAssertEqual(pixels[(30 * 96 + 36) * 4 + 3], 255)
            }
        }

        let fractionalCrop = #"<feGaussianBlur stdDeviation="0" x="24.5" y="18" width="24" height="24" result="crop"/>"#
        let cropped = try scene(fractionalCrop, source: source)
        let identity = try scene(fractionalCrop + #"<feGaussianBlur in="crop" stdDeviation="0"/>"#, source: source)
        let systemCropped = try renderSystemSVG(cropped, width: 96, height: 64)
        let metalCropped = try await renderSVG(SVGMVGDocument(scene: cropped))
        let systemIdentity = try renderSystemSVG(identity, width: 96, height: 64)
        let metalIdentity = try await renderSVG(SVGMVGDocument(scene: identity))
        XCTAssertTrue(systemIdentity == systemCropped)
        XCTAssertTrue(metalIdentity == metalCropped)
        for pixels in [systemIdentity, metalIdentity] {
            XCTAssertEqual(pixels[(30 * 96 + 24) * 4 + 3], 128)
            XCTAssertEqual(pixels[(30 * 96 + 25) * 4 + 3], 255)
        }
    }

    func testOversizedSVGBlurMatchesFiniteSurfaceAndLocalReplay() async throws {
        func scene(origin: Int, extent: Int) throws -> SVGScene {
            let xml = """
            <svg width="100" height="80">
              <filter id="blur" filterUnits="userSpaceOnUse" x="\(origin)" y="\(origin)"
                      width="\(extent)" height="\(extent)">
                <feGaussianBlur stdDeviation="2" x="20" y="12" width="60" height="60"/>
              </filter>
              <rect x="16" y="18" width="36" height="30" fill="seagreen" filter="url(#blur)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "blur.svg", limits: SVGLimits()).scene()
        }
        let oversized = try scene(origin: -10000, extent: 100000)
        let finite = try scene(origin: 0, extent: 100)
        let system = try renderSystemSVG(oversized, width: 100, height: 80)
        XCTAssertEqual(system, try renderSystemSVG(finite, width: 100, height: 80))
        let document = try SVGMVGDocument(scene: oversized)
        let metal = try await renderSVG(document)
        let finiteMetal = try await renderSVG(SVGMVGDocument(scene: finite))
        XCTAssertEqual(metal, finiteMetal)
        for pixels in [system, metal] {
            XCTAssertEqual(pixels[(26 * 100 + 19) * 4 + 3], 0)
            XCTAssertGreaterThan(pixels[(26 * 100 + 20) * 4 + 3], 200)
            XCTAssertGreaterThan(pixels[(30 * 100 + 54) * 4 + 3], 0)
        }
        let tile = PixelRect(x: 15, y: 25, width: 45, height: 20)
        let partial = try await renderSVG(document, tile: tile)
        let cropped = (25..<45).flatMap { y in Array(metal[(y * 100 + 15) * 4..<(y * 100 + 60) * 4]) }
        XCTAssertEqual(partial, cropped)
    }

    func testLargeSVGBlurPreservesGaussianMassAndLocalReplay() async throws {
        func coverage(at pixel: Int, ink: Range<Int>, sigma: Double) -> Double {
            let radius = Int(ceil(3 * sigma))
            func weight(_ offset: Int) -> Double {
                let distance = Double(offset) / sigma
                return abs(offset) <= radius ? exp(-0.5 * distance * distance) : 0
            }
            let total = (-radius...radius).reduce(0) { $0 + weight($1) }
            return ink.reduce(0) { $0 + weight($1 - pixel) } / total
        }
        let width = 320, height = 128
        for (sigmaX, sigmaY, colorSpace) in [(300.0, 2.0, "sRGB"), (300.0, 400.0, "linearRGB")] {
            let xml = """
            <svg width="\(width)" height="\(height)">
              <filter id="blur" filterUnits="userSpaceOnUse" x="0" y="0" width="320" height="128"
                      color-interpolation-filters="\(colorSpace)">
                <feGaussianBlur stdDeviation="\(sigmaX) \(sigmaY)" x="10" y="10" width="300" height="108"/>
              </filter>
              <rect x="40" y="38" width="240" height="52" fill="#2080c0" fill-opacity=".5" filter="url(#blur)"/>
            </svg>
            """
            let scene = try SVGDocument(data: Data(xml.utf8), source: "wide-blur.svg", limits: SVGLimits()).scene()
            let system = try renderSystemSVG(scene, width: width, height: height)
            let document = try SVGMVGDocument(scene: scene)
            let metal = try await renderSVG(document)
            for (x, y) in [(12, 64), (160, 38), (160, 64), (308, 84), (9, 64)] {
                let alpha = x < 10 ? 0 : 0.5 * coverage(at: x, ink: 40..<280, sigma: sigmaX)
                    * coverage(at: y, ink: 38..<90, sigma: sigmaY)
                let offset = (y * width + x) * 4
                for (channel, component) in [32.0, 128, 192, 255].enumerated() {
                    let expected = Int((component * alpha).rounded())
                    XCTAssertEqual(Int(system[offset + channel]), expected, accuracy: 1, "system (\(x), \(y))")
                    XCTAssertEqual(Int(metal[offset + channel]), expected, accuracy: 1, "Metal (\(x), \(y))")
                }
            }
            let tile = PixelRect(x: 99, y: 32, width: 92, height: 33)
            let partial = try await renderSVG(document, tile: tile)
            let crop = (32..<65).flatMap { y in Array(metal[(y * width + 99) * 4..<(y * width + 191) * 4]) }
            XCTAssertEqual(partial, crop)
        }
    }

    func testFilterNamedInputsPaintAndBackdrop() async throws {
        let svg = """
        <svg width="100" height="80">
          <filter id="named" filterUnits="userSpaceOnUse" x="0" y="0" width="40" height="12">
            <feFlood x="0" y="0" width="12" height="12" flood-color="red" result="tone"/>
            <feFlood x="0" y="0" width="12" height="12" flood-color="blue" result="tone"/>
            <feOffset in="later" dx="12" result="shifted"/>
            <feBlend in="tone" in2="SourceAlpha" result="later"/>
            <feMerge><feMergeNode in="shifted"/><feMergeNode in="later"/></feMerge>
          </filter>
          <rect x="24" width="12" height="12" fill="white" filter="url(#named)"/>
          <filter id="back" filterUnits="userSpaceOnUse" x="0" y="0" width="90" height="15">
            <feOffset in="BackgroundImage" dx="20"/>
          </filter>
          <g transform="translate(0 20)" enable-background="new 6 0 7 12">
            <rect x="5" width="10" height="12" fill="lime"/>
            <g transform="translate(3 0)"><g filter="url(#back)"/></g>
            <rect x="50" width="10" height="12" fill="red"/>
          </g>
          <filter id="stroke" filterUnits="userSpaceOnUse" x="0" y="40" width="16" height="16">
            <feOffset in="StrokePaint"/>
          </filter>
          <rect x="5" y="44" width="4" height="4" fill="none" stroke="red" stroke-width="0" filter="url(#stroke)"/>
          <pattern id="p" patternUnits="userSpaceOnUse" width="8" height="8">
            <rect width="4" height="8" fill="lime"/>
          </pattern>
          <filter id="paint" filterUnits="userSpaceOnUse" x="20" y="40" width="32" height="16">
            <feComposite in="FillPaint" in2="SourceAlpha" operator="in"/>
          </filter>
          <rect x="24" y="44" width="16" height="8" fill="url(#p)" filter="url(#paint)"/>
          <defs><rect id="stamp" width="6" height="6" fill="white"/></defs>
          <filter id="image" filterUnits="userSpaceOnUse" x="60" y="40" width="20" height="16">
            <feFlood flood-color="red" result="base"/>
            <feImage href="#stamp" x="66" y="46" width="6" height="6" result="ink"/>
            <feMerge><feMergeNode in="base"/><feMergeNode in="ink"/></feMerge>
          </filter>
          <rect x="60" y="40" width="20" height="16" filter="url(#image)"/>
        </svg>
        """
        let drawing = try SVGDocument(data: Data(svg.utf8), source: "inputs.svg", limits: SVGLimits()).scene()
        let doc = try SVGMVGDocument(scene: drawing)
        let metal = try await renderSVG(doc)
        let partial = try await renderSVG(doc, tile: PixelRect(x: 24, y: 22, width: 50, height: 30))
        let crop = (22..<52).flatMap { y in Array(metal[(y * 100 + 24) * 4 ..< (y * 100 + 74) * 4]) }
        XCTAssertEqual(partial, crop)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 80, bitsPerComponent: 8,
            bytesPerRow: 400, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 80)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(drawing, in: ctx)
        ctx.flush()
        let system = try withExtendedLifetime(ctx) {
            Array(UnsafeRawBufferPointer(start: try XCTUnwrap(ctx.data), count: metal.count))
        }
        let blue: [UInt8] = [0, 0, 255, 255], green: [UInt8] = [0, 255, 0, 255]
        let clear: [UInt8] = [0, 0, 0, 0], black: [UInt8] = [0, 0, 0, 255], red: [UInt8] = [255, 0, 0, 255]
        let white: [UInt8] = [255, 255, 255, 255]
        for (x, y, color) in [(4, 5, blue), (16, 5, blue), (28, 5, black), (38, 5, clear),
                              (8, 25, green), (25, 25, clear), (28, 25, green), (56, 25, red),
                              (72, 25, clear), (2, 42, red), (26, 46, green), (30, 46, clear),
                              (34, 46, green), (42, 46, clear), (62, 43, red), (69, 48, white), (74, 48, red)] {
            let index = (y * 100 + x) * 4
            XCTAssertEqual(Array(system[index..<index + 4]), color, "system (\(x), \(y))")
            XCTAssertEqual(Array(metal[index..<index + 4]), color, "Metal (\(x), \(y))")
        }
    }

    func testTileNamedInputKeepsPeriodAndClipsBothRegions() async throws {
        let drawing = try SVGDocument(data: Data("""
        <svg width="48" height="32">
          <filter id="tile" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
            <feFlood x="12" y="6" width="8" height="8" flood-color="lime"/>
            <feOffset dx="2" dy="2" result="shifted"/>
            <feFlood flood-color="blue"/>
            <feTile in="shifted" x="3" y="3" width="34" height="19"/>
          </filter>
          <rect width="48" height="32" filter="url(#tile)"/>
        </svg>
        """.utf8), source: "tile.svg", limits: SVGLimits()).scene()
        let doc = try SVGMVGDocument(scene: drawing)
        let metal = try await renderSVG(doc)
        let rect = PixelRect(x: 9, y: 5, width: 18, height: 14)
        let partial = try await renderSVG(doc, tile: rect)
        let expectedPartial = (5..<19).flatMap { y in
            Array(metal[(y * 48 + 9) * 4 ..< (y * 48 + 27) * 4])
        }
        XCTAssertEqual(partial, expectedPartial)

        let ctx = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 192, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 32)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(drawing, in: ctx)
        ctx.flush()
        try withExtendedLifetime(ctx) {
            let pixels = try XCTUnwrap(ctx.data)
            XCTAssertEqual(Array(UnsafeRawBufferPointer(start: pixels, count: metal.count)), metal)
        }
        for y in 0..<32 {
            for x in 0..<48 {
                let i = (y * 48 + x) * 4
                let inside = (3..<37).contains(x) && (3..<22).contains(y)
                let green = inside && (x + 4) % 8 >= 2 && (y + 2) % 8 >= 2
                XCTAssertEqual(Array(metal[i..<i + 4]), green ? [0, 255, 0, 255] : [0, 0, 0, 0], "\(x), \(y)")
            }
        }

        let fractional = try SVGDocument(data: Data("""
        <svg width="48" height="32">
          <filter id="tile" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
            <feFlood x="12.5" y="6.5" width="8" height="8" flood-color="lime"/>
            <feTile x="3" y="3" width="34" height="19"/>
          </filter>
          <rect width="48" height="32" filter="url(#tile)"/>
        </svg>
        """.utf8), source: "fractional.svg", limits: SVGLimits()).scene()
        let filled = try await renderSVG(SVGMVGDocument(scene: fractional))
        ctx.clear(CGRect(x: 0, y: 0, width: 48, height: 32))
        try SVGSystemRenderer.draw(fractional, in: ctx)
        ctx.flush()
        try withExtendedLifetime(ctx) {
            let raw = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            for y in 3..<22 {
                for x in 3..<37 {
                    let alpha = (y * 48 + x) * 4 + 3
                    XCTAssertEqual(Int(filled[alpha]), 255, accuracy: 1)
                    // A quarter-covered 8-bit Core Graphics corner quantizes
                    // before its alpha is scaled back by the tile pass.
                    XCTAssertEqual(Int(raw[alpha]), 255, accuracy: 4)
                }
            }
        }
    }

    func testTurbulenceSeedStitchAndSubregion() async throws {
        func scene(seed: String, octaves: String = "3") throws -> SVGScene {
            let xml = """
            <svg width="48" height="32">
              <filter id="noise" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32"
                      color-interpolation-filters="sRGB">
                <feTurbulence in="ignored" type="fractalNoise" seed="\(seed)" numOctaves="\(octaves)"
                              baseFrequency=".05 .08" stitchTiles="stitch" x="4" y="4" width="32" height="24"/>
              </filter>
              <rect width="48" height="32" fill="red" filter="url(#noise)"/>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "noise.svg", limits: SVGLimits()).scene()
        }
        let first = try scene(seed: "20")
        let metal = try await renderSVG(SVGMVGDocument(scene: first))
        let same = try await renderSVG(SVGMVGDocument(scene: scene(seed: "20.75")))
        let changed = try await renderSVG(SVGMVGDocument(scene: scene(seed: "21")))
        let flat = try await renderSVG(SVGMVGDocument(scene: scene(seed: "21", octaves: "0")))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 48, height: 32, bitsPerComponent: 8,
            bytesPerRow: 192, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.translateBy(x: 0, y: 32)
        ctx.scaleBy(x: 1, y: -1)
        try SVGSystemRenderer.draw(first, in: ctx)
        ctx.flush()
        let system = try withExtendedLifetime(ctx) {
            let data = try XCTUnwrap(ctx.data)
            return Array(UnsafeRawBufferPointer(start: data, count: 48 * 32 * 4))
        }
        XCTAssertEqual(metal, same)
        XCTAssertNotEqual(metal, changed)
        XCTAssertLessThanOrEqual(zip(system, metal).map { abs(Int($0) - Int($1)) }.max() ?? 0, 1)
        let middle = (16 * 48 + 20) * 4
        for i in 0..<4 {
            XCTAssertEqual(Int(flat[middle + i]), i < 3 ? 64 : 128, accuracy: 1)
        }
        XCTAssertEqual(metal[(16 * 48 + 3) * 4 + 3], 0)
        XCTAssertEqual(metal[(16 * 48 + 36) * 4 + 3], 0)
        let left = (16 * 48 + 4) * 4, right = (16 * 48 + 35) * 4
        for i in 0..<4 {
            XCTAssertEqual(Int(metal[left + i]), Int(metal[right + i]), accuracy: 24)
        }

        let narrow = try SVGDocument(data: Data("""
        <svg width="48" height="32">
          <filter id="n" filterUnits="userSpaceOnUse" x="0" y="0" width="48" height="32">
            <feTurbulence type="fractalNoise" baseFrequency="1e12 0" x="0" width=".000000001"/>
          </filter>
          <rect width="48" height="32" filter="url(#n)"/>
        </svg>
        """.utf8), source: "narrow.svg", limits: SVGLimits()).scene()
        let narrowMetal = try await renderSVG(SVGMVGDocument(scene: narrow))
        ctx.clear(CGRect(x: 0, y: 0, width: 48, height: 32))
        try SVGSystemRenderer.draw(narrow, in: ctx)
        ctx.flush()
        try withExtendedLifetime(ctx) {
            let data = try XCTUnwrap(ctx.data)
            XCTAssertTrue(UnsafeRawBufferPointer(start: data, count: 48 * 32 * 4).allSatisfy { $0 == 0 })
        }
        XCTAssertTrue(narrowMetal.allSatisfy { $0 == 0 })
    }

    func testGradientBorderAndSlice() async throws {
        let doc = try document("""
        <defs><linearGradient id="base"><stop stop-color="#f00"/><stop offset="1" stop-color="#00f"/></linearGradient>
        <linearGradient id="edge" href="#base" gradientTransform="translate(1 0) scale(-1 1)"/></defs>
        <rect x="10" y="10" width="80" height="30" stroke-width="6" fill="none" stroke="url(#edge)"/>
        <svg x="20" y="50" width="60" height="20" viewBox="0 0 10 10" preserveAspectRatio="xMidYMid slice">
            <circle cx="5" cy="5" r="5" fill="lime"/>
        </svg>
        """)
        let data = try await renderSVG(doc)
        XCTAssertGreaterThan(data[(10 * 100 + 15) * 4 + 2], 220)
        XCTAssertGreaterThan(data[(10 * 100 + 85) * 4], 220)
        XCTAssertEqual(data[(15 * 100 + 50) * 4 + 3], 0)
        XCTAssertEqual(data[(49 * 100 + 50) * 4 + 3], 0)
        XCTAssertEqual(data[(60 * 100 + 50) * 4 + 1], 255)
        XCTAssertEqual(data[(70 * 100 + 50) * 4 + 3], 0)
    }

    func testViewportReflow() async throws {
        let source = Data("<svg width='80' height='40'><rect width='50%' height='100%'/></svg>".utf8)
        let parsed = try SVGDocument(data: source, source: "viewport.svg", limits: SVGLimits())
        let small = try SVGMVGDocument(scene: parsed.scene())
        let wide = try SVGMVGDocument(scene: parsed.scene(viewport: .init(width: 120, height: 40)))
        let a = try await small.displayList(), b = try await wide.displayList()
        XCTAssertNotEqual(a.id, b.id)
        let reused = try await small.page(at: 0).displayList()
        XCTAssertEqual(a.id, reused.id)
        let first = try await renderSVG(small), second = try await renderSVG(wide)
        XCTAssertEqual(first[(10 * 80 + 50) * 4 + 3], 0)
        XCTAssertEqual(second[(10 * 120 + 50) * 4 + 3], 255)
        let inferred = try viewport(Data("<svg width='1in' viewBox='0 0 10 5'/>".utf8))
        XCTAssertEqual(inferred.bounds.size, Size2D(width: 96, height: 48))
    }

    func testHiddenTextAndImageContributeToClipBoundsWithoutPainting() async throws {
        func scene(visibility: String) throws -> SVGScene {
            let xml = """
            <svg width="96" height="48">
              <clipPath id="half" clipPathUnits="objectBoundingBox"><rect width=".5" height="1"/></clipPath>
              <g clip-path="url(#half)">
                <rect width="40" height="20" fill="green"/>
                <text x="60" y="16" font-family="Helvetica" font-size="16"
                      \(visibility)>H</text>
              </g>
              <g clip-path="url(#half)" transform="translate(0 24)">
                <rect width="40" height="20" fill="green"/>
                <image x="60" width="16" height="20" href="unavailable.png" visibility="collapse"/>
              </g>
            </svg>
            """
            let document = try SVGDocument(data: Data(xml.utf8), source: "hidden-bounds.svg", limits: SVGLimits())
            return try document.scene(text: SVGCoreTextProvider())
        }
        let hidden = try scene(visibility: #"visibility="hidden""#)
        let reference = try scene(visibility: #"opacity="0""#)
        let system = try renderSystemSVG(hidden, width: 96, height: 48)
        let systemReference = try renderSystemSVG(reference, width: 96, height: 48)
        let metal = try await renderSVG(SVGMVGDocument(scene: hidden))
        let metalReference = try await renderSVG(SVGMVGDocument(scene: reference))
        XCTAssertTrue(system == systemReference)
        XCTAssertTrue(metal == metalReference)
        XCTAssertTrue(hidden.accessibility.isEmpty)
        XCTAssertNil(hidden.hitTest(.init(x: 64, y: 10)))
        for pixels in [system, metal] {
            XCTAssertEqual(pixels[(10 * 96 + 28) * 4 + 3], 255)
            XCTAssertEqual(pixels[(34 * 96 + 30) * 4 + 3], 255)
            XCTAssertEqual(pixels[(10 * 96 + 64) * 4 + 3], 0)
            XCTAssertEqual(pixels[(34 * 96 + 64) * 4 + 3], 0)
        }
    }

    func testClipTransformOriginUsesDeclaredCoordinateSpace() async throws {
        func scene(boxTransform: String, userTransform: String) throws -> SVGScene {
            let xml = """
            <svg width="144" height="80">
              <defs>
                <clipPath id="box" clipPathUnits="objectBoundingBox" \(boxTransform)>
                  <rect x=".25" y=".25" width=".375" height=".5"/>
                </clipPath>
                <clipPath id="user" clipPathUnits="userSpaceOnUse" \(userTransform)>
                  <rect x="50" y="36" width="20" height="20"/>
                </clipPath>
              </defs>
              <rect id="wide" x="8" y="4" width="64" height="32" fill="green" clip-path="url(#box)"/>
              <rect id="narrow" x="80" y="4" width="48" height="32" fill="green" clip-path="url(#box)"/>
              <svg x="10" y="38" width="100" height="40" viewBox="20 30 100 40">
                <rect id="nested" x="20" y="30" width="100" height="40" fill="blue" clip-path="url(#user)"/>
              </svg>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "clip-origin.svg", limits: SVGLimits()).scene()
        }
        let anchored = try scene(boxTransform: #"transform="scale(2 1)" transform-origin="center""#,
                                 userTransform: #"style="transform: scale(2, 1); transform-origin: 50% 50%""#)
        let explicit = try scene(boxTransform: #"transform="matrix(2 0 0 1 -.5 0)""#,
                                 userTransform: #"transform="matrix(2 0 0 1 -70 0)""#)
        XCTAssertEqual(anchored.hitTest(.init(x: 12, y: 16))?.instance.node, "wide")
        XCTAssertEqual(anchored.hitTest(.init(x: 84, y: 16))?.instance.node, "narrow")
        XCTAssertNil(anchored.hitTest(.init(x: 120, y: 16)))
        XCTAssertEqual(anchored.hitTest(.init(x: 50, y: 50))?.instance.node, "nested")
        XCTAssertNil(anchored.hitTest(.init(x: 75, y: 50)))
        let system = try renderSystemSVG(anchored, width: 144, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: anchored))
        XCTAssertTrue(system == (try renderSystemSVG(explicit, width: 144, height: 80)))
        let metalReference = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == metalReference)
        for pixels in [system, metal] {
            XCTAssertEqual(pixels[(16 * 144 + 12) * 4 + 3], 255)
            XCTAssertEqual(pixels[(16 * 144 + 120) * 4 + 3], 0)
            XCTAssertEqual(pixels[(50 * 144 + 50) * 4 + 3], 255)
        }
    }

    func testGradientTransformOriginBindsPerViewportAndObjectBox() async throws {
        func scene(object: String, first: String, second: String, shared: Bool) throws -> SVGScene {
            let xml = """
            <svg width="144" height="80">
              <style>#box { transform-origin: 25% 50% }</style>
              <defs>
                <linearGradient id="stops"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient>
                <linearGradient id="box" href="#stops" \(object)/>
                <linearGradient id="viewport" href="#stops" gradientUnits="userSpaceOnUse"
                                x1="40" x2="80" \(first)/>
                <linearGradient id="other" href="#stops" gradientUnits="userSpaceOnUse"
                                x1="40" x2="80" \(second)/>
              </defs>
              <rect x="8" y="4" width="64" height="24" fill="url(#box)"/>
              <rect x="80" y="4" width="48" height="24" fill="url(#box)"/>
              <svg x="4" y="36" width="60" height="36" viewBox="20 30 60 36">
                <rect x="20" y="30" width="60" height="36" fill="url(#viewport)"/>
              </svg>
              <svg x="76" y="36" width="64" height="36" viewBox="28 30 64 36">
                <rect x="28" y="30" width="64" height="36" fill="url(#\(shared ? "viewport" : "other"))"/>
              </svg>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "gradient-origin.svg", limits: SVGLimits()).scene()
        }
        let anchored = try scene(object: #"gradientTransform="scale(2 1)""#,
                                 first: #"gradientTransform="scale(2 1)" transform-origin="center""#,
                                 second: "", shared: true)
        let explicit = try scene(object: #"gradientTransform="matrix(2 0 0 1 -.25 0)" style="transform-origin: 0 0""#,
                                 first: #"gradientTransform="matrix(2 0 0 1 -50 0)""#,
                                 second: #"gradientTransform="matrix(2 0 0 1 -60 0)""#, shared: false)
        let system = try renderSystemSVG(anchored, width: 144, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: anchored))
        XCTAssertTrue(system == (try renderSystemSVG(explicit, width: 144, height: 80)))
        let metalReference = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == metalReference)
        for pixels in [system, metal] {
            XCTAssertEqual(pixels[(54 * 144 + 36) * 4 + 3], 255)
            XCTAssertNotEqual(pixels[(54 * 144 + 36) * 4], pixels[(54 * 144 + 108) * 4])
        }
    }

    func testClipDefinitionsIgnoreRootDisplayAndUseOnlyDirectShapes() async throws {
        let xml = """
        <svg width="100" height="80">
          <defs>
            <rect id="shape" width="16" height="20"/>
            <g id="group"><rect width="16" height="20"/></g>
            <symbol id="symbol"><rect width="16" height="20"/></symbol>
            <use id="indirect" href="#shape"/>
            <clipPath id="crop" display="none">
              <use href="#shape" x="4"/>
              <use href="#group" x="24"/>
              <use href="#symbol" x="44"/>
              <use href="#indirect" x="64"/>
              <rect x="84" width="16" height="20" display="none"/>
            </clipPath>
          </defs>
          <rect id="clipped" width="100" height="20" clip-path="url(#crop)" fill="blue"/>
          <use href="#group" x="24" y="28" fill="lime"/>
          <use href="#symbol" x="44" y="28" fill="lime"/>
          <use href="#indirect" x="64" y="28" fill="lime"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "clip-children.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        XCTAssertEqual(scene.hitTest(.init(x: 10, y: 8))?.instance.node, "clipped")
        for x in [30, 50, 70, 90] {
            XCTAssertNil(scene.hitTest(.init(x: Double(x), y: 8)))
        }
        for pixels in [system, metal] {
            XCTAssertEqual(pixels[(8 * 100 + 10) * 4 + 3], 255)
            for x in [30, 50, 70, 90] {
                XCTAssertEqual(pixels[(8 * 100 + x) * 4 + 3], 0)
            }
            for x in [30, 50, 70] {
                XCTAssertEqual(pixels[(36 * 100 + x) * 4 + 3], 255)
            }
        }
    }

    func testMaskDefinitionIgnoresRootEffectsButAppliesChildEffects() async throws {
        let xml = """
        <svg width="100" height="80">
          <filter id="empty" width="0"><feFlood/></filter>
          <mask id="gate" mask-type="alpha"><rect width="100" height="48"/></mask>
          <mask id="m" mask-type="alpha" display="none" opacity=".2"
                filter="url(#empty)" mask="url(#gate)">
            <rect x="8" y="8" width="20" height="20" opacity=".5"/>
            <rect x="32" y="8" width="20" height="20"/>
            <rect x="56" y="8" width="16" height="20" display="none"/>
            <rect x="76" y="8" width="16" height="20" filter="url(#empty)"/>
          </mask>
          <rect width="100" height="48" fill="lime" mask="url(#m)"/>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "mask-definition-style.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        for pixels in [system, metal] {
            for (x, alpha) in [(16, 128), (40, 255), (64, 0), (84, 0)] {
                XCTAssertEqual(Int(pixels[(16 * 100 + x) * 4 + 3]), alpha, accuracy: 1, "x = \(x)")
            }
        }
    }

    func testNestedViewportAutoOverflowPreservesDrawingAndHits() async throws {
        let xml = """
        <svg width="100" height="80">
          <svg x="12" y="16" width="12" height="8" viewBox="-4 -3 6 4" overflow="auto">
            <rect id="overflow" x="-8" y="-7" width="16" height="15" fill="green"/>
          </svg>
          <svg x="52" y="16" width="12" height="8" viewBox="-4 -3 6 4">
            <rect id="clipped" x="-8" y="-7" width="16" height="15" fill="green"/>
          </svg>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "nested-overflow.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        for (x, y, id) in [(7, 12, "overflow"), (56, 19, "clipped"), (47, 12, nil), (69, 23, nil)] {
            XCTAssertEqual(scene.hitTest(.init(x: Double(x), y: Double(y)))?.instance.node, id)
            for pixels in [system, metal] {
                XCTAssertEqual(pixels[(y * 100 + x) * 4 + 3], id == nil ? 0 : 255)
            }
        }
    }

    func testSymbolPlacementUsesContentReferenceAndClippedInstanceViewport() async throws {
        func scene(_ body: String) throws -> SVGScene {
            let xml = """
            <svg width="160" height="100">
              <svg x="8" y="6" width="140" height="88" viewBox="0 0 140 88">\(body)</svg>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "symbol-placement.svg", limits: SVGLimits()).scene()
        }
        let anchored = try scene("""
        <symbol id="offset" x="6" y="4" width="40" height="20" refX="20" transform="translate(2 0)"
                viewBox="10 20 20 20" preserveAspectRatio="xMaxYMid meet">
          <rect id="large" x="0" y="15" width="40" height="30" fill="green"/>
        </symbol>
        <symbol id="keyword" x="4" y="1" width="20" height="24" refX="center" refY="75%" viewBox="0 0 10 12">
          <rect id="small" width="10" height="12" fill="blue"/>
        </symbol>
        <symbol id="zero" width="20" height="20" refX="0" viewBox="10 0 10 10">
          <rect id="explicit-zero" x="10" width="10" height="10" fill="red"/>
        </symbol>
        <use href="#offset" x="44" y="12" width="48" transform="scale(2 1)"/>
        <use href="#keyword" x="52" y="70"/>
        <use href="#zero" x="92" y="56"/>
        """)
        let explicit = try scene("""
        <g transform="scale(2 1) translate(44 12) translate(2 0)">
          <svg x="-32" y="4" width="48" height="20" viewBox="10 20 20 20" preserveAspectRatio="xMaxYMid meet">
            <rect x="0" y="15" width="40" height="30" fill="green"/>
          </svg>
        </g>
        <svg x="46" y="53" width="20" height="24" viewBox="0 0 10 12">
          <rect width="10" height="12" fill="blue"/>
        </svg>
        <svg x="112" y="56" width="20" height="20" viewBox="10 0 10 10">
          <rect x="10" width="10" height="10" fill="red"/>
        </svg>
        """)
        let system = try renderSystemSVG(anchored, width: 160, height: 100)
        let metal = try await renderSVG(SVGMVGDocument(scene: anchored))
        XCTAssertTrue(system == (try renderSystemSVG(explicit, width: 160, height: 100)))
        let metalReference = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == metalReference)
        for (x, y, id) in [(90, 30, "large"), (62, 64, "small"), (126, 68, "explicit-zero"),
                           (135, 30, nil), (90, 43, nil), (105, 68, nil)] {
            XCTAssertEqual(anchored.hitTest(.init(x: Double(x), y: Double(y)))?.instance.node, id)
            for pixels in [system, metal] {
                XCTAssertEqual(pixels[(y * 160 + x) * 4 + 3], id == nil ? 0 : 255)
            }
        }
    }

    func testSVGStyleIgnoresUnsupportedTypesBeforeResolvingImports() async throws {
        let xml = """
        <svg width="100" height="80">
          <style type="application/unsupported">@import "unused.css"; rect { fill: red }</style>
          <style type="text/CSS">#valid { fill: blue }</style>
          <rect width="20" height="20" fill="lime"/>
          <rect id="valid" x="24" width="20" height="20" fill="lime"/>
        </svg>
        """
        let document = try SVGDocument(data: Data(xml.utf8), source: "style-type.svg", limits: SVGLimits())
        XCTAssertTrue(document.references.isEmpty)
        let scene = try document.scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        for pixels in [system, metal] {
            let first = (8 * 100 + 8) * 4, second = (8 * 100 + 32) * 4
            XCTAssertEqual(Array(pixels[first..<(first + 4)]), [0, 255, 0, 255])
            XCTAssertEqual(Array(pixels[second..<(second + 4)]), [0, 0, 255, 255])
        }
    }

    func testShapeLengthsSeparateDocumentViewportFromPercentagesAndWritingMode() async throws {
        func scene(_ body: String) throws -> SVGScene {
            let xml = """
            <svg width="160" height="120" viewBox="0 0 80 60">
              <svg x="10" y="10" width="40" height="30" viewBox="0 0 40 30">\(body)</svg>
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "svg-length-context.svg", limits: SVGLimits()).scene()
        }
        let relative = try scene("""
        <rect id="physical" x="5vw" y="5vh" width="calc(10vw + 10%)" height="5vmin" fill="green"/>
        <rect id="logical" writing-mode="vertical-rl" x="50%" y="10vb" width="10vi" height="5vb" fill="blue"/>
        <g font-size="5vb">
          <line x1="1em" x2="calc(1em + 1ex + 25%)" y1="1vh" y2="1vh" stroke="red"/>
        </g>
        """)
        let explicit = try scene("""
        <rect x="8" y="6" width="20" height="6" fill="green"/>
        <rect x="20" y="16" width="12" height="8" fill="blue"/>
        <line x1="6" x2="19" y1="1.2" y2="1.2" stroke="red"/>
        """)
        let system = try renderSystemSVG(relative, width: 160, height: 120)
        let metal = try await renderSVG(SVGMVGDocument(scene: relative))
        XCTAssertTrue(system == (try renderSystemSVG(explicit, width: 160, height: 120)))
        let metalReference = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == metalReference)
        XCTAssertEqual(relative.hitTest(.init(x: 55, y: 37))?.instance.node, "physical")
        XCTAssertEqual(relative.hitTest(.init(x: 70, y: 58))?.instance.node, "logical")
        XCTAssertNil(relative.hitTest(.init(x: 86, y: 58)))
    }

    func testNestedSVGPositionAndSizeResolveFontRelativeLengths() async throws {
        func scene(_ body: String) throws -> SVGScene {
            let xml = """
            <svg width="200" height="120" viewBox="0 0 100 60" font-size="10" xmlns="http://www.w3.org/2000/svg">
              \(body)
            </svg>
            """
            return try SVGDocument(data: Data(xml.utf8), source: "svg-viewport-font-lengths.svg", limits: SVGLimits()).scene()
        }
        let relative = try scene("""
        <g font-size="12">
          <svg x="calc(1em + 5%)" y="2ex" width="calc(2em + 10%)" height="calc(1rem + 10vh)"
               viewBox="0 0 34 22" overflow="hidden">
            <rect id="clipped" x="-5" y="-5" width="50" height="36" fill="green"/>
            <rect id="local" x="50%" y="50%" width="3" height="4" fill="blue"/>
          </svg>
        </g>
        """)
        // In root user coordinates the viewport is (17, 12, 34, 22).
        // The child percentages use that viewport, and the outer viewBox doubles both axes.
        let explicit = try scene("""
        <rect x="17" y="12" width="34" height="22" fill="green"/>
        <rect x="34" y="23" width="3" height="4" fill="blue"/>
        """)
        let system = try renderSystemSVG(relative, width: 200, height: 120)
        let metal = try await renderSVG(SVGMVGDocument(scene: relative))
        XCTAssertTrue(system == (try renderSystemSVG(explicit, width: 200, height: 120)))
        let metalReference = try await renderSVG(SVGMVGDocument(scene: explicit))
        XCTAssertTrue(metal == metalReference)
        XCTAssertEqual(relative.hitTest(.init(x: 36, y: 26))?.instance.node, "clipped")
        XCTAssertEqual(relative.hitTest(.init(x: 70, y: 48))?.instance.node, "local")
        XCTAssertNil(relative.hitTest(.init(x: 32, y: 26)))
    }

    func testSVGGeometryInheritanceUsesApplicablePresentationAttributes() async throws {
        let xml = """
        <svg width="100" height="80">
          <g x="30">
            <rect id="initial" x="inherit" y="6" width="20" height="12" fill="lime"/>
          </g>
          <g style="x: 30px">
            <rect id="explicit" x="inherit" y="26" width="20" height="12" fill="lime"/>
          </g>
        </svg>
        """
        let scene = try SVGDocument(data: Data(xml.utf8), source: "svg-geometry-inheritance.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        for (x, y, id) in [(10, 10, "initial"), (35, 10, nil), (10, 30, nil), (35, 30, "explicit")] {
            XCTAssertEqual(scene.hitTest(.init(x: Double(x), y: Double(y)))?.instance.node, id)
            for pixels in [system, metal] {
                XCTAssertEqual(pixels[(y * 100 + x) * 4 + 3], id == nil ? 0 : 255)
            }
        }
    }

    func testHiddenClipGeometryDoesNotRevealContent() async throws {
        let doc = try document("""
        <style>.hidden { display: none }</style>
        <defs><clipPath id="crop"><rect class="hidden" width="100" height="80"/></clipPath></defs>
        <rect width="100" height="80" clip-path="url(#crop)" fill="red"/>
        <rect width="10" height="10" fill="blue"/>
        """)
        let bytes = try await renderSVG(doc)
        XCTAssertEqual(bytes[(40 * 100 + 50) * 4 + 3], 0)
        XCTAssertEqual(bytes[(5 * 100 + 5) * 4 + 2], 255)
    }

    func testSingularTransformHidesSubtree() async throws {
        let scene = try SVGDocument(data: Data("""
            <svg width="8" height="8"><g transform="scale(0)"><rect width="8" height="8"/></g></svg>
            """.utf8), source: "hidden.svg", limits: SVGLimits()).scene()
        XCTAssertNil(scene.hitTest(.init(x: 0, y: 0)))
        let bytes = try await renderSVG(SVGMVGDocument(scene: scene))
        XCTAssertTrue(bytes.allSatisfy { $0 == 0 })
    }

    func testInvalidLocalUseReferencesLeaveSiblingVisible() async throws {
        let svg = ##"""
        <svg width="100" height="80">
          <use href="#missing"/>
          <use id="self" href="#self"/>
          <rect x="40" y="8" width="12" height="10" fill="lime"/>
        </svg>
        """##
        let scene = try SVGDocument(data: Data(svg.utf8), source: "invalid-use.svg", limits: SVGLimits()).scene()
        let system = try renderSystemSVG(scene, width: 100, height: 80)
        let metal = try await renderSVG(SVGMVGDocument(scene: scene))
        let expected: [UInt8] = (0..<80).flatMap { y in
            (0..<100).flatMap { x in
                (40..<52).contains(x) && (8..<18).contains(y) ? [0, 255, 0, 255] : [0, 0, 0, 0]
            }
        }
        XCTAssertEqual(system, expected)
        XCTAssertEqual(metal, expected)
    }

    func testInvalidOrUnsupportedContent() {
        for body in ["<script/>", "<defs><script/></defs>", "<g onclick='x()'/>", "<image href='file:///a'/>",
                     "<g id=''/>", "<rect filter='url(https://example.org/f.svg#f)'/>",
                     "<g xmlns='urn:other' onclick='x()'/>", "<g>", "<foreignObject/>"] {
            XCTAssertThrowsError(try document(body), body)
        }
        XCTAssertThrowsError(try viewport(Data("<!DOCTYPE svg><svg/>".utf8)))
        XCTAssertThrowsError(try document(String(repeating: "<g>", count: 100) + String(repeating: "</g>", count: 100)))
    }
}
