import Foundation
import GraphicsCoreHB
import GraphicsCore
@_spi(MVG) @_spi(Testing) import SVG
import SVGHBText
import XCTest

@MainActor
final class TextTests: XCTestCase {
    private func scene(_ body: String, provider: any SVGTextProvider = SVGHarfBuzzProvider()) throws -> SVGScene {
        let xml = "<svg width='400' height='240'>\(body)</svg>"
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        return try doc.scene(text: provider)
    }

    private func layouts(_ scene: SVGScene) -> [SVGTextLayout] {
        scene.commands.compactMap { if case .glyphs(let l, _) = $0 { return l }; return nil }
    }

    func testAffineTextClipBox() throws {
        try checkAffineTextClipBox(singleRun: false)
    }

    func testSingleRunTextClipBox() throws {
        try checkAffineTextClipBox(singleRun: true)
    }

    // Keep shaping identical while optionally withholding selection contours.
    private struct SelectionProvider: SVGTextProvider {
        var providesSelection = true

        struct Geometry: TextGeometry {
            let base: any TextGeometry
            let providesSelection: Bool
            var mapping: TextMapping { base.mapping }
            func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit? {
                try base.hitTest(point, nearest: nearest)
            }
            func carets(at point: GraphicsCore.TextRange) throws -> [TextCaret] { try base.carets(at: point) }
            func selection(_ range: GraphicsCore.TextRange) throws -> [TextSelectionGeometry] {
                providesSelection ? try base.selection(range) : []
            }
        }

        func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
            let layout = try SVGHarfBuzzProvider().layout(request)
            return try SVGTextLayout(text: layout.text, geometry: Geometry(base: layout.geometry, providesSelection: providesSelection))
        }
    }

    func testProviderTextClipBox() throws {
        try checkAffineTextClipBox(singleRun: true, provider: SelectionProvider())
    }

    func testOutlineTextClipBox() throws {
        try checkAffineTextClipBox(singleRun: true, provider: SelectionProvider(providesSelection: false))
    }

    private func checkAffineTextClipBox(singleRun: Bool, provider: any SVGTextProvider = SVGHarfBuzzProvider()) throws {
        // Relative offsets preserve one run and the first glyph advance. Both cells
        // fit inside the visible rectangle, unlike the empty corners of their union.
        for (matrix, x, y) in [("1 0 -1 1", 40, 40), (".8 .6 -.6 .8", 24, 32)] {
            let text = singleRun ? """
            <text transform="matrix(\(matrix) 40 20)" dx="0 \(x)" dy="0 \(y)" font-size="4"
              visibility="hidden" stroke="blue" stroke-width="4">HH</text>
            """ : """
            <text transform="matrix(\(matrix) 40 20)" font-size="4" visibility="hidden"><tspan
              x="0" y="0" stroke="blue" stroke-width="4">H</tspan><tspan
              x="\(x)" y="\(y)">H</tspan></text>
            """
            let content = """
            <rect id="ink" x="20" y="10" width="40" height="60" aria-label="Rectangle"/>
            \(text)
            """
            for box in ["fill-box", "stroke-box"] {
                let drawing = try scene("<g clip-path='circle() \(box)'>\(content)</g>", provider: provider)
                let paths = drawing.definitions.values.flatMap { $0 }.compactMap { command -> [PathElement2D]? in
                    guard case .path(let path, _, _) = command else { return nil }
                    return path
                }
                let circle = try PathMeasure(XCTUnwrap(paths.first), tolerance: 0.05).bounds
                XCTAssertEqual(circle, Rect2D(origin: .init(x: 20, y: 20), size: .init(width: 40, height: 40)))
                XCTAssertNil(drawing.hitTest(.init(x: 40, y: 18)))
                XCTAssertEqual(drawing.hitTest(.init(x: 40, y: 22))?.instance.node, "ink")

                // Scaling the instance about the same left edge must leave x=20 fixed.
                let instance = try scene("""
                <defs><g id="pair">\(content)</g></defs>
                <use href="#pair" transform-box="\(box)" transform="scale(2 1)"/>
                """, provider: provider)
                XCTAssertEqual(instance.accessibility.map(\.bounds), [
                    Rect2D(origin: .init(x: 20, y: 10), size: .init(width: 80, height: 60))
                ])
            }
        }
    }

    func testInlineTextBlend() throws {
        for (style, groups) in [("mix-blend-mode:screen", 1), ("isolation:isolate", 1),
                                ("mix-blend-mode:normal", 0), ("mix-blend-mode:invalid", 0)] {
            for content in ["HH", "<tspan>H</tspan><tspan>H</tspan>"] {
                let drawing = try scene("""
                <text font-size="24"><tspan x="8 52" y="30" style="\(style)">\(content)</tspan><tspan
                  x="52" y="65">H</tspan></text>
                """)
                let starts = drawing.commands.filter { if case .beginGroup = $0 { return true }; return false }
                XCTAssertEqual(starts.count, groups, "\(style) \(content)")
                XCTAssertNotNil(drawing.hitTest(.init(x: 58, y: 24)))
            }
        }
    }

    func testInlineTextMask() throws {
        for content in ["HH", "<tspan>H</tspan><tspan>H</tspan>"] {
            let drawing = try scene("""
            <mask id="half" maskContentUnits="objectBoundingBox">
              <rect width=".5" height="1" fill="white"/>
            </mask>
            <text font-size="20"><tspan x="8 52" y="30" mask="url(#half)">\(content)</tspan><tspan
              x="52" y="65">H</tspan></text>
            """)
            let masks = drawing.commands.compactMap { command -> SVGInstance? in
                guard case .beginGroup(let group) = command else { return nil }
                return group.mask
            }
            XCTAssertEqual(masks.count, 1, content)
            // Masks affect paint, not the geometric hit area of the hidden H.
            XCTAssertNotNil(drawing.hitTest(.init(x: 58, y: 24)))
            XCTAssertNotNil(drawing.hitTest(.init(x: 58, y: 59)))
        }
    }

    func testInlineTextClipBox() throws {
        func circle(_ box: String, nested: Bool, fixed: Bool) throws -> Rect2D {
            let glyph = nested ? "<tspan>H</tspan>" : "H"
            let effect = fixed ? "vector-effect='non-scaling-stroke'" : ""
            let drawing = try scene("""
            <text transform="scale(2)" font-size="16"><tspan x="10 40" y="30" clip-path="circle() \(box)"
              stroke="blue" stroke-width="8" \(effect)>\(glyph)\(glyph)</tspan></text>
            """)
            let paths = drawing.definitions.values.flatMap { $0 }.compactMap { command -> [PathElement2D]? in
                guard case .path(let path, _, _) = command else { return nil }
                return path
            }
            XCTAssertEqual(paths.count, 1)
            return try PathMeasure(XCTUnwrap(paths.first), tolerance: 0.05).bounds
        }
        let fill = try circle("fill-box", nested: false, fixed: false)
        for nested in [true, false] {
            let diameter = nested ? 8.0 : 4.0
            let box = try circle("stroke-box", nested: nested, fixed: !nested)
            XCTAssertEqual(box.origin.x, fill.origin.x - diameter / 2, accuracy: 1e-8)
            XCTAssertEqual(box.size.width, fill.size.width + diameter, accuracy: 1e-8)
        }
    }

    func testFixedTextClipBox() throws {
        func circle(_ transform: String, stroke: String) throws -> Rect2D {
            let drawing = try scene("""
            <text transform="\(transform)" x="40" y="40" font-size="12" clip-path="circle() stroke-box"
                  vector-effect="non-scaling-stroke" stroke="\(stroke)" stroke-width="8">H</text>
            """)
            let paths = drawing.definitions.values.flatMap { $0 }.compactMap { command -> [PathElement2D]? in
                guard case .path(let path, _, _) = command else { return nil }
                return path
            }
            return try PathMeasure(XCTUnwrap(paths.first), tolerance: 0.05).bounds
        }
        for (transform, diameter) in [("scale(2)", 4.0), ("scale(.5)", 16.0)] {
            let fill = try circle(transform, stroke: "none")
            let box = try circle(transform, stroke: "blue")
            XCTAssertEqual(box.size.width, fill.size.width + diameter, accuracy: 1e-8)
            XCTAssertEqual(box.origin.x, fill.origin.x - diameter / 2, accuracy: 1e-8)
        }
    }

    func testTextStrokeClipBox() throws {
        func circle(_ box: String, onText: Bool, stroke: String) throws -> Rect2D {
            let clip = "clip-path='circle() \(box)'"
            let drawing = try scene("""
            <g \(onText ? "" : clip)>
              <text x="60" y="60" font-size="24" \(onText ? clip : "")><tspan
                stroke="\(stroke)" stroke-width="12">H</tspan></text>
            </g>
            """)
            let paths = drawing.definitions.values.flatMap { $0 }.compactMap { command -> [PathElement2D]? in
                guard case .path(let path, _, _) = command else { return nil }
                return path
            }
            XCTAssertEqual(paths.count, 1)
            return try PathMeasure(XCTUnwrap(paths.first), tolerance: 0.05).bounds
        }
        for onText in [true, false] {
            let fill = try circle("fill-box", onText: onText, stroke: "none")
            XCTAssertEqual(try circle("fill-box", onText: onText, stroke: "blue"), fill)
            XCTAssertEqual(try circle("stroke-box", onText: onText, stroke: "none"), fill)
            let pen = try circle("stroke-box", onText: onText, stroke: "blue")
            // A uniform pen adds six units at each extreme, independent of font metrics.
            XCTAssertEqual(pen.origin.x, fill.origin.x - 6, accuracy: 1e-8)
            XCTAssertEqual(pen.origin.y, fill.origin.y - 6, accuracy: 1e-8)
            XCTAssertEqual(pen.size.width, fill.size.width + 12, accuracy: 1e-8)
            XCTAssertEqual(pen.size.height, fill.size.height + 12, accuracy: 1e-8)
        }
    }

    func testContextStrokeOrigin() throws {
        let drawing = try scene("""
        <defs>
          <text id="label" x="40" y="64" fill="black" font-size="24" transform-box="border-box"
                transform="scale(2 1)"><tspan stroke="context-stroke" stroke-width="8">A</tspan>B</text>
          <use id="relay" href="#label" stroke="context-fill"/>
        </defs>
        <a href="#first"><use href="#relay" fill="red"/></a>
        <a href="#second"><use href="#relay" x="120" fill="none"/></a>
        """)
        XCTAssertEqual(drawing.accessibility.count, 2)
        let parts = layouts(drawing)
        guard parts.count == 4 else { return XCTFail("Expected two runs per instance") }
        // Only the first use has a pen. Its pivot is x=36, the other's is x=40.
        for (index, left, link) in [(0, 44.0, "#first"), (1, 160.0, "#second")] {
            let hit = try XCTUnwrap(drawing.hitTest(.init(x: left + 1, y: 60)))
            XCTAssertEqual(hit.link, link)
            XCTAssertNil(drawing.hitTest(.init(x: left - 1, y: 60)))
            let range = parts[index * 2].geometry.mapping.coverage
            let selection = try drawing.selection(range, in: hit.instance)
            XCTAssertEqual(try XCTUnwrap(selection.first?.contours.first?.map(\.x).min()), left, accuracy: 0.001)
        }
    }

    func testStrokeServerOrigin() throws {
        for (stroke, left) in [("url(#empty)", 40.0), ("url(#negative)", 40),
                               ("url(#tile)", 40), ("url(#tile) red", 44),
                               ("url(#clear)", 44), ("url(#solid)", 44)] {
            let drawing = try scene("""
            <defs>
              <linearGradient id="empty" href="#empty"/>
              <radialGradient id="negative" r="-1"><stop/></radialGradient>
              <pattern id="tile" width="1" height="1"/>
              <linearGradient id="clear"><stop stop-opacity="0"/></linearGradient>
              <radialGradient id="solid" r="0"><stop stop-color="red"/></radialGradient>
            </defs>
            <a href="#link"><text x="40" y="64" font-size="24" transform-box="border-box"
              transform="scale(2 1)"><tspan stroke="\(stroke)" stroke-width="8">A</tspan>B</text></a>
            """)
            let first = try XCTUnwrap(layouts(drawing).first)
            let instance = try XCTUnwrap(drawing.accessibility.first?.instance)
            let selection = try drawing.selection(first.geometry.mapping.coverage, in: instance)
            XCTAssertEqual(try XCTUnwrap(selection.first?.contours.first?.map(\.x).min()), left, accuracy: 0.001, stroke)
            XCTAssertEqual(drawing.hitTest(.init(x: left + 1, y: 60))?.link, "#link", stroke)
            XCTAssertNil(drawing.hitTest(.init(x: left - 1, y: 60)), stroke)
        }
    }

    func testTspanTransformReference() throws {
        // A span is not a transformable element. Its pen can still expand the
        // parent's stroke box. Without a pen the pivot is x=40, with one x=36.
        for (stroke, pivot) in [("none", 40.0), ("url(#missing)", 40), ("url(#other) none", 40),
                                ("url(#missing) red", 36), ("url(#Paint)", 36), ("url(#paint)", 40)] {
            let drawing = try scene("""
            <defs><rect id="other" width="1" height="1"/>
              <linearGradient id="Paint"><stop stop-color="red"/></linearGradient></defs>
            <a href="#link"><text x="40" y="64" font-size="24" transform-box="stroke-box"
             transform="scale(2 1)"><tspan stroke="\(stroke)" stroke-width="8" transform="skewX(30)"
             transform-origin="center" transform-box="fill-box"><tspan style="transform:scale(0);transform-box:border-box">A</tspan></tspan>B</text></a>
            """)
            let parts = layouts(drawing)
            let source = try XCTUnwrap(parts.first?.geometry.mapping.coverage.source)
            let instance = try XCTUnwrap(drawing.accessibility.first?.instance)
            let selection = try drawing.selection(source.range(0..<2, in: .unicodeScalar), in: instance)
            let left = try XCTUnwrap(selection.first?.contours.first?.map(\.x).min())
            XCTAssertEqual(left, 80 - pivot, accuracy: 0.001, stroke)
            let next = try XCTUnwrap(selection.last?.contours.first?.map(\.x).min())
            let advance = try XCTUnwrap(parts.last?.geometry.mapping.carets.first?.position.x)
            XCTAssertEqual(next, 2 * advance - pivot, accuracy: 0.001, stroke)
            XCTAssertEqual(drawing.hitTest(.init(x: 80 - pivot + 1, y: 60))?.link, "#link", stroke)
            XCTAssertNil(drawing.hitTest(.init(x: 80 - pivot - 1, y: 60)), stroke)
        }
    }

    func testInvalidTextValuesRecoverAndZeroSizeAllowsExplicitChildSize() throws {
        let drawing = try scene("""
        <text x="10" y="50" font-size="0"><tspan font-size="24">A</tspan></text>
        <text x="20" y="80" font-size="0">Invisible</text>
        <text x="30" y="110" font-size="-20" font-weight="1500" text-anchor="bad" rotate="5mm">B</text>
        <text x="40" y="140"><text>Ignored</text>C</text>
        """)
        let parts = layouts(drawing)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts.compactMap { $0.text.runs.first?.fontSize }, [24, 16, 16])
        XCTAssertEqual(parts.compactMap { $0.geometry.mapping.carets.first?.position.x }, [10, 30, 40])
    }

    func testPositionListsKeepCombinedGraphemesTogether() throws {
        let drawing = try scene("""
        <text x="2em" y="80 110" font-size="20" rotate="0 45 0">и<tspan fill="green">̆</tspan>X</text>
        """)
        let parts = layouts(drawing)
        XCTAssertEqual(parts.map { $0.geometry.mapping.coverage.bounds }, [0..<2, 2..<3])
        let first = try XCTUnwrap(parts.first?.geometry.mapping.carets.first?.position)
        let next = try XCTUnwrap(parts.last?.geometry.mapping.carets.first?.position)
        XCTAssertEqual(first.x, 40, accuracy: 0.01)
        XCTAssertEqual(first.y, 80, accuracy: 0.01)
        XCTAssertEqual(next.y, 80, accuracy: 0.01)
    }

    func testIgnoredAbsoluteCoordinateDoesNotSplitShaping() throws {
        let natural = try scene("<text x='24' y='80' font-size='32' font-family='Times'>ÅV</text>")
        let positioned = try scene("<text x='24 300' y='80 150' font-size='32' font-family='Times'>ÅV</text>")
        let expected = layouts(natural)
        let actual = layouts(positioned)
        XCTAssertEqual(actual.map { $0.geometry.mapping.coverage.bounds }, [0..<3])
        XCTAssertEqual(actual.flatMap { $0.geometry.mapping.carets.map(\.position) },
                       expected.flatMap { $0.geometry.mapping.carets.map(\.position) })
        XCTAssertEqual(actual.flatMap { $0.text.runs.flatMap(\.glyphs).map(\.id.value) },
                       expected.flatMap { $0.text.runs.flatMap(\.glyphs).map(\.id.value) })
    }

    func testFontRelativeTextCoordinatesUseFontMetrics() throws {
        let drawing = try scene("<text x='0.5em' y='3.1ex' font-size='48'>Text</text>")
        let layout = try XCTUnwrap(layouts(drawing).first)
        let run = try XCTUnwrap(layout.text.runs.first)
        let metrics = try layout.text.fonts.face(run.font).metrics
        let start = try XCTUnwrap(layout.geometry.mapping.carets.first).position
        XCTAssertEqual(start.x, 24, accuracy: 0.01)
        XCTAssertEqual(start.y, 3.1 * 48 * (metrics.xHeight ?? 0.5), accuracy: 0.01)
    }

    func testHorizontalRTLAnchorsUseTheChunkDirection() throws {
        let drawing = try scene("""
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="pair" x="8" y="58" text-anchor="end">AA</text>
          </defs>
          <g font-family="Boxes" font-size="40" direction="rtl">
            <text x="48" y="26">A<tspan direction="ltr">A</tspan></text>
            <use href="#pair"/>
            <text x="28" y="90" text-anchor="middle">AA</text>
          </g>
        """)
        let origins: [Double] = layouts(drawing).flatMap(\.text.runs).flatMap { run in
            run.glyphs.map { run.runToUser.tx + $0.position.x }
        }
        XCTAssertEqual(origins, [8, 28, 8, 28, 8, 28])
    }

    func testRelativeTextSizeUsesInstanceAncestry() throws {
        struct SizeCheck: SVGTextProvider {
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
                XCTAssertEqual(request.font.size, 40, accuracy: 1e-8)
                return try NativeVerticalText().layout(request)
            }
        }
        for body in [
            #"<g font-size="20"><text font-size="200%">A</text></g>"#,
            #"<g font-size="20"><g font-size="2em"><text>A</text></g></g>"#,
            ##"<defs><text id="t" font-size="50%">A</text></defs><use href="#t" font-size="80"/>"##,
            #"<text font-size="10"><tspan font-size="2rem">A</tspan></text>"#,
            #"<g font-size="0"><text font-size="40">A</text></g>"#
        ] {
            let xml = "<svg width='100' height='100' font-size='20'>\(body)</svg>"
            let doc = try SVGDocument(data: Data(xml.utf8), source: "size.svg", limits: SVGLimits())
            XCTAssertEqual(layouts(try doc.scene(text: SizeCheck())).count, 1, body)
        }
    }

    func testRelativeTextWeightUsesInstanceAncestry() throws {
        struct WeightCheck: SVGTextProvider {
            let expected: Double
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
                XCTAssertEqual(request.font.descriptor.weight, expected)
                return try NativeVerticalText().layout(request)
            }
        }
        for (body, expected) in [
            (#"<g font-weight="bold"><text font-weight="lighter">A</text></g>"#, 400.0),
            (#"<g font-weight="700"><g font-weight="bolder"><g><text>A</text></g></g></g>"#, 900),
            (#"<g font-weight="100"><text font-weight="bolder">A</text></g>"#, 400),
            (##"<defs><text id="t" font-weight="lighter">A</text></defs><use href="#t" font-weight="900"/>"##, 700),
            (#"<text font-weight="bolder"><tspan font-size="24">A</tspan></text>"#, 700)
        ] {
            let drawing = try scene(body, provider: WeightCheck(expected: expected))
            XCTAssertEqual(layouts(drawing).count, 1)
        }
    }

    func testSVGFontShorthandUsesUnitlessSizeAndLonghandPrecedence() throws {
        struct FontCheck: SVGTextProvider {
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
                XCTAssertEqual(request.font.descriptor.weight, 700)
                XCTAssertEqual(request.font.descriptor.families, ["Noto Sans"])
                guard case .italic = request.font.style else { throw SVGError.invalidGeometry }
                return try NativeVerticalText().layout(request)
            }
        }
        let drawing = try scene("""
        <text x="20" y="60" font="bold italic 64 Noto Sans">A</text>
        <text x="20" y="120" font="700 italic 64 Noto Sans" font-size="45">B</text>
        """, provider: FontCheck())
        XCTAssertEqual(layouts(drawing).flatMap { $0.text.runs.map(\.fontSize) }, [64, 45])
    }

    func testPositionListAnchorsEachChunkBeforeInheritingTheInlinePen() throws {
        let drawing = try scene("""
        <text x="100" y="60 100" text-anchor="middle">ABC</text>
        <text x="100" y="60" text-anchor="middle">A<tspan fill="red">B</tspan><tspan y="120">C</tspan></text>
        """, provider: NativeVerticalText())
        let origins = try layouts(drawing).flatMap(\.text.runs).map { run in
            let glyph = try XCTUnwrap(run.glyphs.first)
            return Point2D(x: run.runToUser.tx + glyph.position.x, y: run.runToUser.ty + glyph.position.y)
        }
        XCTAssertEqual(origins.map(\.x), [95, 100, 110, 90, 100, 115])
        XCTAssertEqual(origins.map(\.y), [60, 100, 100, 60, 60, 120])
    }

    func testNegativeSpacingAnchorsTheActualSpanAndWordSpacingAddsAtSeparators() throws {
        let drawing = try scene("""
        <text x="100" y="60" text-anchor="middle" letter-spacing="-10000"><tspan font-size-adjust=".3">A</tspan>BC</text>
        <text x="100" y="120" text-anchor="middle" word-spacing="-10000">A B</text>
        <text x="20" y="180" word-spacing="20" letter-spacing="2">A<tspan xml:space="preserve">&#160;</tspan>B</text>
        """, provider: NativeVerticalText())
        let origins = try layouts(drawing).flatMap(\.text.runs).map { run in
            let glyph = try XCTUnwrap(run.glyphs.first)
            return run.runToUser.tx + glyph.position.x
        }
        XCTAssertEqual(origins, [10090, 95, -9895, 5085, 95, -4895, 20, 42, 64])
    }

    func testFontSizeAdjustUsesTheFaceMetricsAndPreservesComputedEm() throws {
        let drawing = try scene("""
        <text x="5em" y="2ex" font-size="20" font-size-adjust=".3" text-anchor="middle">A<tspan>B</tspan><tspan font-size-adjust="none">C</tspan></text>
        <text x="30" y="70" font-size="20" font-size-adjust="0">D<tspan font-size-adjust="none">E</tspan></text>
        """, provider: NativeVerticalText())
        let parts = layouts(drawing)
        XCTAssertEqual(parts.flatMap { $0.text.runs.map(\.fontSize) }, [10, 10, 20, 20])
        let origins = try parts.map { try XCTUnwrap($0.geometry.mapping.carets.first?.position) }
        for (point, x) in zip(origins, [90.0, 95, 100, 30]) { XCTAssertEqual(point.x, x, accuracy: 1e-8) }
        for point in origins.prefix(3) { XCTAssertEqual(point.y, 12, accuracy: 1e-8) }
    }

    func testLegacyKerningPercentAndZeroControlNativeKerning() throws {
        struct KerningCheck: SVGTextProvider, SVGTextShaper {
            func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
                XCTAssertEqual(font.features.values["kern"], 0)
                return try NativeVerticalText().shape(input, font: font)
            }
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
                try request.positioned(shape(request.input, font: request.font))
            }
        }
        let drawing = try scene("""
        <text x="100" y="50" text-anchor="middle" kerning="10%">AB</text>
        <text x="20" y="90" kerning="0" letter-spacing="2">CD</text>
        """, provider: KerningCheck())
        let parts = layouts(drawing)
        XCTAssertEqual(parts.count, 2)
        let first = try XCTUnwrap(parts.first)
        let gap = hypot(400.0, 240.0) / sqrt(2.0) / 10
        XCTAssertEqual(first.text.runs[0].runToUser.tx, 90 - gap / 2, accuracy: 1e-8)
        // Compare placed origins, which include the run's original positions.
        let run = first.text.runs[1]
        XCTAssertEqual(run.runToUser.tx + run.glyphs[0].position.x, 100 + gap / 2, accuracy: 1e-8)
        let last = try XCTUnwrap(parts.last?.text.runs.last)
        XCTAssertEqual(last.runToUser.tx + last.glyphs[0].position.x, 32, accuracy: 1e-8)
    }

    func testInheritedKerningRetainsTheDeclaringFontMetric() throws {
        let relative = try scene("""
        <text x="20" y="40" font-size="20" kerning="1ex">A<tspan font-size="40">B</tspan>C</text>
        """, provider: NativeVerticalText())
        let absolute = try scene("""
        <text x="20" y="40" font-size="20" kerning="12">A<tspan font-size="40">B</tspan>C</text>
        """, provider: NativeVerticalText())
        let percent = try scene("""
        <text x="20" y="40" font-size="20" kerning="10%">A<tspan font-size="40">B</tspan>C</text>
        """, provider: NativeVerticalText())
        let zero = try scene("""
        <text x="20" y="40" font-size="0" kerning="1ex"><tspan font-size="20">AB</tspan></text>
        """, provider: NativeVerticalText())
        func positions(_ drawing: SVGScene) -> [Double] {
            layouts(drawing).flatMap(\.text.runs).flatMap { run in
                run.glyphs.map { run.runToUser.tx + $0.position.x }
            }
        }
        XCTAssertEqual(positions(absolute), [20, 42, 64])
        XCTAssertEqual(positions(relative), positions(absolute))
        XCTAssertEqual(positions(zero), [20, 30])
        let gap = hypot(400.0, 240.0) / sqrt(2.0) / 10
        let inheritedPercent = positions(percent)
        XCTAssertEqual(inheritedPercent.count, 3)
        for (index, x) in inheritedPercent.enumerated() {
            XCTAssertEqual(x, 20 + Double(index) * (10 + gap), accuracy: 1e-8)
        }
    }

    func testTextPatternObjectBoundsFollowTheDeclaringTextElement() throws {
        let drawing = try scene("""
          <defs><pattern id="ink" width=".5" height=".5" patternContentUnits="objectBoundingBox">
            <rect width=".25" height=".25" fill="red"/>
          </pattern></defs>
          <text x="10" y="50" font-size="24" fill="url(#ink)">A<tspan x="55">B</tspan><tspan x="100" fill="url(#ink)">@</tspan></text>
          """)
        let placements = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        guard placements.count == 3 else { return XCTFail("Expected an ink mask for each text fragment") }
        XCTAssertEqual(placements[0], placements[1])
        XCTAssertGreaterThan(placements[0].a, 100)
        XCTAssertEqual(placements[0].tx, 10, accuracy: 0.01)
        XCTAssertLessThan(placements[2].a, 30)
        XCTAssertEqual(placements[2].tx, 100, accuracy: 0.01)
        let glyphMasks = drawing.definitions.values.flatMap { $0 }.filter {
            if case .glyphs = $0 { return true }
            return false
        }
        XCTAssertEqual(glyphMasks.count, 3)
    }

    func testObjectBoxFilterUsesPositionedGlyphCells() throws {
        let flood = """
        <filter id="box" x="0" y="0" width="1" height="1"><feFlood flood-color="green"/></filter>
        """
        let cases = [
            (#"<text x="20" y="50" font-size="20" filter="url(#box)">A<tspan x="90" y="70" visibility="hidden">B</tspan></text>"#,
             Rect2D(origin: .init(x: 20, y: 34), size: .init(width: 80, height: 40))),
            (#"<text x="20" y="50" font-size="20">A<tspan x="60" y="80" filter="url(#box)">B</tspan></text>"#,
             Rect2D(origin: .init(x: 60, y: 64), size: .init(width: 10, height: 20))),
            (#"<text x="20" y="50" font-size="20">A<tspan filter="url(#box)"><tspan x="60" y="80">B</tspan><tspan x="100" y="60" visibility="hidden">C</tspan><tspan x="80" y="70">D</tspan></tspan></text>"#,
             Rect2D(origin: .init(x: 60, y: 44), size: .init(width: 50, height: 40))),
            (#"<g filter="url(#box)"><text x="20" y="50" font-size="20" transform="translate(15 6)">A</text></g>"#,
             Rect2D(origin: .init(x: 35, y: 40), size: .init(width: 10, height: 20))),
            (#"<text x="20" y="50" font-size="20" letter-spacing="30" filter="url(#box)">AB<tspan>C</tspan></text>"#,
             Rect2D(origin: .init(x: 20, y: 34), size: .init(width: 90, height: 20))),
        ]
        for (body, expected) in cases {
            let drawing = try scene(flood + body, provider: NativeVerticalText())
            let groups = drawing.commands.compactMap { command -> SVGGroup? in
                if case .beginGroup(let group) = command { return group }
                return nil
            }
            XCTAssertEqual(groups.map(\.region), [expected], body)
        }
    }

    func testTextPatternUnderlineInheritsTheDeclaringElementsPaint() throws {
        let drawing = try scene("""
          <pattern id="ink" width=".5" height=".5" patternContentUnits="objectBoundingBox">
            <rect width=".25" height=".25" fill="blue"/>
          </pattern>
          <text x="10" y="50" font-size="24" fill="url(#ink)" fill-opacity=".5" text-decoration="underline">A<tspan x="60" fill="red" fill-opacity="1">B</tspan></text>
          """)
        let placements = drawing.commands.compactMap { command -> Affine2D? in
            guard case .pattern(_, _, _, _, let placement) = command else { return nil }
            return placement
        }
        XCTAssertEqual(placements.count, 3)
        XCTAssertEqual(Set(placements).count, 1)
        let opacity = drawing.commands.compactMap { command -> Double? in
            guard case .beginGroup(let group) = command, group.mask != nil else { return nil }
            return group.opacity
        }
        XCTAssertEqual(opacity, [0.5, 0.5, 0.5])
    }

    func testTextLanguageFollowsUseInstances() throws {
        struct LanguageCheck: SVGTextProvider {
            let expected: String?

            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
                XCTAssertEqual(request.font.language, expected)
                return try SVGHarfBuzzProvider().layout(request)
            }
        }

        let definitions = """
            <defs><g xml:lang="zh-Hans">
              <text id="label" y="30">骨</text>
              <g id="nested"><use href="#label"/></g>
              <text id="local" y="30" lang="ko" xml:lang="zh-Hant">骨</text>
              <text id="span" y="30"><tspan xml:lang="ko">骨</tspan></text>
            </g></defs>
            """
        let cases: [(String, String?)] = [
            (#"<g xml:lang="ja"><text y="30">骨</text></g>"#, "ja"),
            (definitions + ##"<use href="#label" xml:lang="ja"/>"##, "ja"),
            (definitions + ##"<g lang="ja"><use href="#nested"/></g>"##, "ja"),
            (definitions + ##"<use href="#local" xml:lang="ja"/>"##, "zh-Hant"),
            (definitions + ##"<use href="#span" xml:lang="ja"/>"##, "ko"),
            (definitions + ##"<g lang="ja"><use href="#nested" xml:lang=""/></g>"##, nil)
        ]
        for (body, expected) in cases {
            let result = try scene(body, provider: LanguageCheck(expected: expected))
            XCTAssertEqual(layouts(result).count, 1, body)
        }
    }

    func testConditionalSpanDoesNotConsumeCharacterPositions() throws {
        let xml = """
        <svg width="150" height="60"><text y="30" x="10 60" font-size="20">A<tspan
          systemLanguage="ru-RU" fill="red">X</tspan><tref requiredExtensions="urn:unsupported"/>B</text></svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "text.svg", limits: SVGLimits())
        let english = try doc.scene(text: SVGHarfBuzzProvider(), preferredLanguages: ["en"])
        let russian = try doc.scene(text: SVGHarfBuzzProvider(), preferredLanguages: ["ru"])
        XCTAssertEqual(layouts(english).first?.geometry.mapping.coverage.source.text, "AB")
        XCTAssertEqual(layouts(russian).first?.geometry.mapping.coverage.source.text, "AXB")
        XCTAssertEqual(english.hitTest(.init(x: 65, y: 24))?.text?.sources.first?.bounds, 1..<2)
    }

    func testTrefCopiesCharactersWithReferringStyleAndPositions() throws {
        let result = try scene(##"""
        <style>#reference { fill:green; font-size:20px }</style>
        <defs><g id="source" fill="red">A<tspan display="none" x="300">B</tspan>   C</g></defs>
        <text y="40" font-size="12"><tref id="reference" x="30" href="#source"
          xml:space="preserve">ignored<title>ignored</title></tref></text>
        """##)
        let layout = try XCTUnwrap(layouts(result).first)
        XCTAssertEqual(result.accessibility.map(\.label), ["AB   C"])
        XCTAssertEqual(layout.geometry.mapping.coverage.bounds, 0..<6)
        XCTAssertTrue(layout.text.runs.allSatisfy { $0.fontSize == 20 })
        for command in result.commands {
            if case .glyphs(_, let paint) = command {
                guard case .color(let color) = paint.fill else { return XCTFail() }
                XCTAssertEqual(color.channels, .init(0, 128.0 / 255, 0, 1))
            }
        }
        let hit = try XCTUnwrap(result.hitTest(.init(x: 35, y: 35)))
        XCTAssertEqual(hit.text?.sources.first?.bounds, 0..<1)
        let coverage = layout.geometry.mapping.coverage
        let range = try coverage.source.range(0..<2, in: coverage.unit)
        XCTAssertEqual(try result.selection(range, in: hit.instance).map(\.range.bounds), [0..<1, 1..<2])
    }

    func testTrefSkipsEmptyTargetsWithoutAdvancingCharacterPositions() throws {
        let xml = ##"""
        <svg width="140" height="50" xmlns="http://www.w3.org/2000/svg"
             xmlns:f="urn:foreign" xmlns:xlink="http://www.w3.org/1999/xlink">
          <defs>
            <rect id="valid">Y</rect><text id="alternate">wrong</text>
            <unknown id="unknown">wrong</unknown><f:text id="foreign">wrong</f:text>
            <text id="nested"><tref href="#valid"/></text>
          </defs>
          <text x="10 60 100" y="35" font-size="20">X<tref href="#missing" x="invalid"/><tref href="#unknown"/><tref
            href="#foreign"/><tref href="#nested"/><tref id="self" href="#self">wrong</tref><tref
            href="#valid" display="none"/><tref href="#valid" xlink:href="#alternate"/>Z</text>
        </svg>
        """##
        let doc = try SVGDocument(data: Data(xml.utf8), source: "refs.svg", limits: SVGLimits())
        let result = try doc.scene(text: SVGHarfBuzzProvider())
        XCTAssertEqual(result.accessibility.map(\.label), ["XYZ"])
        for (index, x) in [15.0, 65, 105].enumerated() {
            XCTAssertEqual(result.hitTest(.init(x: x, y: 30))?.text?.sources.first?.bounds, index..<(index + 1))
        }
    }

    func testTrefUsesSuppliedSVGTextWithIsolatedIDsAndBudget() throws {
        let xml = """
        <svg><defs><text id="label">wrong</text></defs>
        <text y="30"><tref href="../assets/words.svg#label"/>-<tref href="../assets/words.svg#tail"/><tref
          href="../assets/ignored.txt#label"/></text></svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "chapters/tref.svg", limits: SVGLimits(inputBytes: 512))
        XCTAssertEqual(doc.references.map(\.reference), ["../assets/words.svg"])
        let source = """
        <svg><g id="label">远<tspan>程</tspan><tref href="missing.svg#ignore"/></g><text id="tail">T</text></svg>
        """
        let resources = ["assets/words.svg": SVGResource(bytes: Data(source.utf8), revision: "1")]
        let provider = SVGHarfBuzzProvider()
        XCTAssertEqual(try doc.scene(resources: resources, text: provider).accessibility.map(\.label), ["远程-T"])
        XCTAssertEqual(try doc.scene(text: provider).accessibility.map(\.label), ["-"])
        let oversized = SVGResource(bytes: Data(repeating: 32, count: 513), revision: "2")
        XCTAssertThrowsError(try doc.scene(resources: ["assets/words.svg": oversized], text: provider)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try scene("<text><tref href='../assets/words.svg#label'/></text>")) {
            guard case SVGError.forbiddenResource = $0 else { return XCTFail("\($0)") }
        }
    }

    func testTrefChargesRepeatedSourceCharactersBeforeWhitespaceCollapse() throws {
        let spaces = String(repeating: " ", count: 24)
        let refs = String(repeating: "<tref href='#source'/>", count: 4)
        let xml = "<svg><defs><text id='source'>\(spaces)</text></defs><text>\(refs)X</text></svg>"
        let doc = try SVGDocument(data: Data(xml.utf8), source: "refs.svg", limits: SVGLimits(visits: 64))
        XCTAssertThrowsError(try doc.scene(text: SVGHarfBuzzProvider())) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }

    func testDecorationUsesDeclaringFillAndStroke() throws {
        let xml = """
        <svg version="1.1" width="400" height="240">
        <text x="10" y="50" fill="blue" fill-opacity=".5" stroke="lime" stroke-opacity=".25"
              stroke-width="2" text-decoration="underline">A<tspan fill="red" fill-opacity="1"
              stroke="none">B</tspan><tspan text-decoration="underline" fill="yellow"
              stroke-width="1">C</tspan><tspan fill="none" stroke="none">D</tspan></text>
        </svg>
        """
        let drawing = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
            .scene(text: SVGHarfBuzzProvider())
        var count = 0
        for command in drawing.commands {
            guard case .path(let path, let paint, _) = command else { continue }
            XCTAssertEqual(path.count, 5)
            guard case .color(let fill) = paint.fill, case .color(let stroke) = paint.stroke else {
                return XCTFail("decoration must retain both paints")
            }
            XCTAssertEqual(fill.channels, count == 1 ? .init(1, 1, 0, 0.5) : .init(0, 0, 1, 0.5))
            XCTAssertEqual(stroke.channels, .init(0, 1, 0, 0.25))
            XCTAssertEqual(paint.style?.width, count == 1 ? 1 : 2)
            count += 1
        }
        // A and B share the parent band. C owns a new one, D resumes the parent.
        XCTAssertEqual(count, 3)
    }

    func testModernDecorationLayersAndSVGFontMetrics() throws {
        let drawing = try scene("""
        <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            underline-position="-2" underline-thickness="2"
            strikethrough-position="4" strikethrough-thickness="1"/>
            <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
        <text x="10" y="40" font-size="20" font-family="Boxes" fill="blue"
          text-decoration="underline from-font"><tspan fill="red" text-decoration="line-through from-font">A</tspan></text>
        """)
        var positions = [Double](), widths = [Double]()
        for command in drawing.commands {
            guard case .path(let path, let paint, _) = command,
                  case .move(let point) = path.first, let pen = paint.style else { continue }
            positions.append(point.y)
            widths.append(pen.width)
        }
        XCTAssertEqual(positions, [44, 32])
        XCTAssertEqual(widths, [4, 2])
    }

    func testDecorationFontRelativeLengths() throws {
        let xml = """
        <svg width="96" height="96" font-size="32" font-family="Boxes" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="1000"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H500V0Z"/></font>
            <text id="pair" x="40" y="80" font-size="16" text-decoration="underline"
              text-decoration-thickness=".125rem" text-underline-offset=".25rem">A</text>
          </defs>
          <text x="40" y="16" font-size="16" text-decoration="underline"
            text-decoration-thickness=".125rem" text-underline-offset=".25rem">A</text>
          <text x="40" y="48" text-decoration="underline" text-decoration-thickness=".125em"
            text-underline-offset=".25em"><tspan font-size="16">A</tspan></text>
          <use href="#pair" font-size="12"/>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "bands.svg", limits: SVGLimits())
        let drawing = try doc.scene(text: SVGHarfBuzzProvider())
        var centers = [Double](), widths = [Double]()
        for command in drawing.commands {
            guard case .path(let path, let paint, _) = command,
                  case .move(let point) = path.first, let pen = paint.style else { continue }
            centers.append(point.y)
            widths.append(pen.width)
        }
        XCTAssertEqual(centers, [24, 56, 88])
        XCTAssertEqual(widths, [4, 4, 4])
    }

    func testExplicitDecorationMetricsAndOpacity() throws {
        let xml = """
        <svg width="96" height="96" font-size="20" font-family="Boxes" fill="blue">
          <defs>
            <font horiz-adv-x="1000"><font-face font-family="Boxes" units-per-em="1000"
              underline-position="-300" underline-thickness="200"/>
              <glyph unicode="A" d="M0 0V500H500V0Z"/></font>
            <text id="pair" x="38" y="80" text-decoration="underline red from-font"><tspan
              fill-opacity="1">A</tspan></text>
          </defs>
          <text x="38" y="16" fill-opacity=".5" text-decoration="underline red from-font"><tspan
            fill-opacity="1">A</tspan></text>
          <text x="38" y="48" text-decoration="underline red from-font"><tspan
            fill-opacity=".5">A</tspan></text>
          <use href="#pair" fill-opacity=".5"/>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "bands.svg", limits: SVGLimits())
        let drawing = try doc.scene(text: SVGHarfBuzzProvider())
        var centers = [Double](), widths = [Double](), alpha = [Double]()
        for command in drawing.commands {
            guard case .path(let path, let paint, _) = command,
                  case .move(let point) = path.first, let pen = paint.style,
                  case .color(let color) = paint.stroke else { continue }
            centers.append(point.y)
            widths.append(pen.width)
            alpha.append(Double(color.channels.w))
        }
        XCTAssertEqual(centers, [22, 54, 86])
        XCTAssertEqual(widths, [4, 4, 4])
        XCTAssertEqual(alpha, [0.5, 1, 0.5])
    }

    func testNestedExplicitDecorationAlpha() throws {
        let drawing = try scene("""
        <text x="8" y="64" font-size="20" fill-opacity=".5" text-decoration="underline red"
          text-underline-offset="8px"><tspan fill-opacity=".25" text-decoration="underline blue"
          text-underline-offset="4px"><tspan fill-opacity="1">A</tspan></tspan></text>
        """)
        var opacity = [Double]()
        for command in drawing.commands {
            guard case .path(_, let paint, _) = command,
                  case .color(let color) = paint.stroke else { continue }
            opacity.append(Double(color.channels.w))
        }
        XCTAssertEqual(opacity, [0.5, 0.25])
    }

    func testOverlineMetricFallback() throws {
        for (metrics, center, thickness) in [
            ("overline-position='9' overline-thickness='2'", 22.0, 4.0),
            ("overline-position='9' overline-thickness='-2'", 22.0, 1.25),
            ("overline-thickness='2'", 24.0, 4.0),
            ("", 24.0, 1.25)
        ] {
            let drawing = try scene("""
            <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10" \(metrics)/>
                <glyph unicode="A" d="M0 0H5V5H0Z"/></font></defs>
            <text x="10" y="40" font-size="20" font-family="Boxes"
                text-decoration="overline from-font">A</text>
            """)
            var positions = [Double](), widths = [Double]()
            for command in drawing.commands {
                guard case .path(let path, let paint, _) = command,
                      case .move(let origin) = path.first, let pen = paint.style else { continue }
                positions.append(origin.y)
                widths.append(pen.width)
            }
            XCTAssertEqual(positions, [center], metrics)
            XCTAssertEqual(widths, [thickness], metrics)
        }
    }

    func testFixedStrokeGlyphBoundaries() throws {
        let body = """
        <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H6V6H0Z"/><glyph unicode=" " horiz-adv-x="1"/></font></defs>
        <text x="13" y="25.5" font-family="Boxes" font-size="15" transform="scale(2)"
              vector-effect="non-scaling-stroke" stroke="lime" stroke-width="4" fill="blue">A A</text>
        """
        for order in ["normal", "stroke"] {
            let source = body.replacingOccurrences(of: "<text ", with: "<text paint-order='\(order)' ")
            let parts = layouts(try scene(source))
            XCTAssertEqual(parts.count, 1)
            let layout = try XCTUnwrap(parts.first)
            XCTAssertEqual(layout.strokeBeforeFill, order == "stroke")
            let strokes = try XCTUnwrap(layout.fixedGlyphStrokes)
            XCTAssertEqual(strokes.ends, [5, 5, 10])
            let starts = strokes.path.compactMap { element -> Point2D? in
                if case .move(let point) = element { return point }
                return nil
            }
            XCTAssertEqual(starts, [.init(x: 13, y: 25.5), .init(x: 19, y: 25.5)])
        }
    }

    func testStrokeFirstGlyphPair() throws {
        let body = """
        <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
        <text x="26" y="51" font-family="Boxes" font-size="30" opacity=".5"
              fill="blue" stroke="lime" stroke-width="4" paint-order="markers stroke fill">AA</text>
        """
        let pairs = layouts(try scene(body))
        XCTAssertEqual(pairs.count, 1)
        let layout = try XCTUnwrap(pairs.first)
        XCTAssertTrue(layout.strokeBeforeFill)
        for (order, strokeFirst) in [("stroke", true), ("fill stroke", false), ("normal", false)] {
            let variant = body.replacingOccurrences(of: "markers stroke fill", with: order)
            XCTAssertEqual(layouts(try scene(variant)).map(\.strokeBeforeFill), [strokeFirst], order)
        }
        let origins = layout.text.runs.flatMap { run in
            run.glyphs.map { Point2D(x: run.runToUser.tx + $0.position.x,
                                    y: run.runToUser.ty + $0.position.y) }
        }
        XCTAssertEqual(origins, [.init(x: 26, y: 51), .init(x: 35, y: 51)])
    }

    func testContinuousStrikeForeground() throws {
        let xml = """
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            strikethrough-position="3" strikethrough-thickness="2"/>
            <glyph unicode="A" d="M0 0V6H5V0Z"/></font></defs>
          <text x="18" y="48" font-family="Boxes" font-size="20" text-decoration="line-through"
            fill="none" stroke="lime" stroke-width="2"><tspan fill="red" fill-opacity=".5"
            stroke="none">A<tspan fill="blue">A</tspan>A</tspan></text>
        </svg>
        """
        enum Ink: Equatable {
            case glyphs
            case strike(Double, Double)
        }
        func order(_ source: String) throws -> [Ink] {
            let drawing = try SVGDocument(data: Data(source.utf8), source: "a.svg", limits: SVGLimits())
                .scene(text: SVGHarfBuzzProvider())
            return drawing.commands.compactMap { command in
                if case .glyphs = command { return .glyphs }
                guard case .path(let path, let paint, _) = command, paint.stroke != nil,
                      path.count == 5, case .move(let left) = path.first,
                      case .line(let right) = path[2] else { return nil }
                XCTAssertEqual(left.y, 40)
                XCTAssertEqual(right.y, 44)
                return .strike(left.x, right.x)
            }
        }
        XCTAssertEqual(try order(xml), [.glyphs, .glyphs, .glyphs, .strike(18, 78)])
        let isolated = xml.replacingOccurrences(of: "<tspan fill=", with: "<tspan opacity='.5' fill=")
        XCTAssertEqual(try order(isolated), [.glyphs, .strike(18, 38), .glyphs, .strike(38, 58),
                                             .glyphs, .strike(58, 78)])
        // An explicit x starts a new chunk even when it equals the previous end.
        let reset = xml.replacingOccurrences(of: "A<tspan fill=", with: "A<tspan x='38' fill=")
        XCTAssertEqual(try order(reset), [.glyphs, .strike(18, 38), .glyphs, .glyphs, .strike(38, 78)])
    }

    func testOutlineDecorationBands() throws {
        let xml = """
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            overline-position="10" overline-thickness="3" underline-position="-4" underline-thickness="3"/>
            <glyph unicode="A" d="M0 0V5H5V0Z"/></font></defs>
          <text x="18" y="48" font-family="Boxes" font-size="20" text-decoration="underline overline"
            fill="none" stroke="lime" stroke-width="2" stroke-opacity=".5"><tspan fill="red"
            stroke="none">A<tspan fill="blue">A</tspan>A</tspan></text>
        </svg>
        """
        let drawing = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
            .scene(text: SVGHarfBuzzProvider())
        let bands = drawing.commands.compactMap { command -> [PathElement2D]? in
            guard case .path(let path, let paint, _) = command, paint.stroke != nil else { return nil }
            XCTAssertNil(paint.fill)
            return path
        }
        let expected: [[PathElement2D]] = [56.0, 28.0].map { y in
            [.move(.init(x: 18, y: y - 3)), .line(.init(x: 78, y: y - 3)),
             .line(.init(x: 78, y: y + 3)), .line(.init(x: 18, y: y + 3)), .close]
        }
        XCTAssertEqual(bands, expected)
    }

    func testContinuousDecorationBand() throws {
        let xml = """
        <svg version="1.1" width="96" height="96">
          <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"
            underline-position="-4" underline-thickness="3"/>
            <glyph unicode="A" d="M0 0V5H5V0Z"/></font></defs>
          <text x="18" y="40" font-family="Boxes" font-size="20" text-decoration="underline"
            fill="blue" fill-opacity=".5" stroke="lime" stroke-width="2"><tspan fill="red" stroke="none">A</tspan><tspan
            stroke="none">A</tspan><tspan fill="red" stroke="none">A</tspan></text>
        </svg>
        """
        func bands(_ source: String) throws -> [[PathElement2D]] {
            let drawing = try SVGDocument(data: Data(source.utf8), source: "a.svg", limits: SVGLimits())
                .scene(text: SVGHarfBuzzProvider())
            return drawing.commands.compactMap {
                guard case .path(let path, let paint, _) = $0, paint.stroke != nil else { return nil }
                return path
            }
        }
        XCTAssertEqual(try bands(xml), [[.move(.init(x: 18, y: 45)), .line(.init(x: 78, y: 45)),
                                         .line(.init(x: 78, y: 51)), .line(.init(x: 18, y: 51)), .close]])
        // Reversed paint order must extend both passes across tspan
        // boundaries, also when the completed strike follows the glyphs.
        for line in ["underline", "line-through"] {
            let reversed = xml.replacingOccurrences(of: "text-decoration=\"underline\"",
                with: "text-decoration='\(line)' paint-order='stroke fill'")
            let drawing = try SVGDocument(data: Data(reversed.utf8), source: "band.svg", limits: SVGLimits())
                .scene(text: SVGHarfBuzzProvider())
            let layers = drawing.commands.compactMap { op -> ([PathElement2D], Paint)? in
                guard case .path(let path, let paint, _) = op else { return nil }
                return (path, paint)
            }
            XCTAssertEqual(layers.count, 2)
            let first = try XCTUnwrap(layers.first), last = try XCTUnwrap(layers.last)
            XCTAssertEqual(first.0, last.0)
            XCTAssertNil(first.1.fill)
            XCTAssertNotNil(first.1.stroke)
            XCTAssertNotNil(last.1.fill)
            XCTAssertNil(last.1.stroke)
        }
        for boundary in ["dx='2'", "opacity='.5'", "text-decoration='underline' stroke='black'"] {
            let split = xml.replacingOccurrences(of: #"stroke="none">A</tspan><tspan fill="#,
                                                 with: boundary + ">A</tspan><tspan fill=")
            XCTAssertEqual(try bands(split).count, boundary == "dx='2'" ? 2 : 3, boundary)
        }
    }

    func testNestedDecorationLengthOwners() throws {
        let drawing = try scene("""
        <text x="8" y="64" font-size="32" text-decoration="underline red"
          text-decoration-thickness=".125em" text-underline-offset=".25em"><tspan
          font-size="20" text-decoration="underline blue" text-decoration-thickness=".1em"
          text-underline-offset=".25em"><tspan font-size="12">A</tspan></tspan></text>
        """)
        var centers = [Double](), widths = [Double]()
        for command in drawing.commands {
            guard case .path(let path, let paint, _) = command,
                  case .move(let point) = path.first, let pen = paint.style else { continue }
            centers.append(point.y)
            widths.append(pen.width)
        }
        XCTAssertEqual(centers, [72, 69])
        XCTAssertEqual(widths, [4, 2])
    }

    func testDecorationOrderOpacityAndExpansionLimit() throws {
        let result = try scene("""
        <text x="20" y="50" text-decoration="underline line-through red" fill-opacity=".25">A</text>
        """)
        let order = result.commands.compactMap { command -> String? in
            switch command {
            case .path(_, let paint, _):
                guard case .color(let color) = paint.stroke else { return "missing stroke" }
                XCTAssertEqual(color.channels, .init(1, 0, 0, 0.25))
                return "line"
            case .glyphs: return "text"
            default: return nil
            }
        }
        XCTAssertEqual(order, ["line", "text", "line"])
        for style in ["dashed", "dotted", "wavy"] {
            XCTAssertThrowsError(try scene("""
            <text y="50" text-decoration="underline \(style)" text-decoration-thickness="0.000001px">A</text>
            """)) { error in
                guard case SVGError.limitExceeded = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testTextLengthSpacingPreservesGlyphWidthAndJoinsUnderline() throws {
        let result = try scene("""
        <text x="100" y="45" font-size="20" text-anchor="middle" textLength="90"
              text-decoration="underline">ABC</text>
        """)
        let layout = try XCTUnwrap(layouts(result).first)
        XCTAssertEqual(layout.text.runs.count, 3)
        XCTAssertTrue(layout.text.runs.allSatisfy { $0.runToUser.a == 1 })
        let lines = result.commands.compactMap { command -> [PathElement2D]? in
            guard case .path(let path, _, _) = command else { return nil }
            return path
        }
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(lines.count, 1)
        guard case .move(let start) = line.first, case .line(let end) = line.last else { return XCTFail() }
        XCTAssertEqual(start.x, 55, accuracy: 0.01)
        XCTAssertEqual(end.x, 145, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(result.hitTest(.init(x: 61, y: 40))?.text?.sources.first?.bounds), 0..<1)
    }

    func testNestedTextLengthsShareAnchorAndPreserveChildAdvance() throws {
        let result = try scene("""
        <text x="100" y="45" font-size="20" text-anchor="middle" textLength="120"
              lengthAdjust="spacingAndGlyphs">A<tspan fill="red" textLength="40"
              lengthAdjust="spacingAndGlyphs">BC</tspan>D</text>
        """)
        let parts = layouts(result)
        XCTAssertEqual(parts.map { $0.geometry.mapping.coverage.bounds }, [0..<1, 1..<3, 3..<4])
        let points = parts.map { $0.geometry.mapping.carets.map(\.position.x) }
        guard points.count == 3 else { return XCTFail() }
        XCTAssertEqual(try XCTUnwrap(points[0].min()), 40, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(points[2].max()), 160, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(points[1].max()) - XCTUnwrap(points[1].min()), 40, accuracy: 0.01)
        let text = try XCTUnwrap(parts.first?.geometry.mapping.coverage.source)
        let instance = try XCTUnwrap(result.hitTest(.init(x: 45, y: 40))?.instance)
        let selection = try result.selection(text.range(1..<3, in: .unicodeScalar), in: instance)
        let xs = selection.flatMap(\.contours).flatMap { $0.map(\.x) }
        XCTAssertEqual(try XCTUnwrap(xs.max()) - XCTUnwrap(xs.min()), 40, accuracy: 0.01)
    }

    func testScriptKeywordsUseParentSizeWithoutChangingAdvances() throws {
        for mode in ["horizontal-tb", "vertical-rl", "vertical-lr"] {
            let body = """
            <text x="90" y="60" writing-mode="\(mode)" font-size="30">A<tspan
            baseline-shift="sub" font-size="15">B<tspan baseline-shift="super">C</tspan>D</tspan><tspan
            baseline-shift="SUPER">E</tspan>F</text>
            """
            let control = body.replacingOccurrences(of: "\"sub\"", with: "\"-6\"")
                .replacingOccurrences(of: "\"super\"", with: "\"5\"")
                .replacingOccurrences(of: "\"SUPER\"", with: "\"10\"")
            let actual = layouts(try scene(body)), expected = layouts(try scene(control))
            XCTAssertEqual(actual.count, 6)
            XCTAssertEqual(expected.count, 6)
            for (part, reference) in zip(actual, expected) {
                XCTAssertEqual(part.geometry.mapping.carets.map(\.position),
                               reference.geometry.mapping.carets.map(\.position), mode)
                let glyphs = part.text.runs.flatMap(\.glyphs)
                let other = reference.text.runs.flatMap(\.glyphs)
                XCTAssertEqual(glyphs.map(\.id), other.map(\.id))
                XCTAssertEqual(glyphs.map(\.advance), other.map(\.advance))
            }
        }
    }

    func testNestedBaselineShiftsKeepTheInlineCursorAndMoveCarets() throws {
        for (mode, axis) in [("horizontal-tb", Point2D(x: 0, y: -1)), ("vertical-rl", Point2D(x: 1, y: 0)),
                             ("vertical-lr", Point2D(x: -1, y: 0))] {
            let body = """
            <text x="90" y="60" writing-mode="\(mode)" font-size="20">A<tspan baseline-shift="20%">B<tspan
            baseline-shift="baseline"><tspan font-size="30" baseline-shift="10%">C</tspan></tspan>D</tspan>E</text>
            """
            let shifted = layouts(try scene(body))
            let unshifted = layouts(try scene(body.replacingOccurrences(of: "20%", with: "0")
                .replacingOccurrences(of: "10%", with: "0")))
            XCTAssertEqual(shifted.count, 5)
            XCTAssertEqual(unshifted.count, shifted.count)
            for ((actual, control), distance) in zip(zip(shifted, unshifted), [0.0, 4, 7, 4, 0]) {
                let moved = try XCTUnwrap(actual.geometry.mapping.carets.first?.position)
                let origin = try XCTUnwrap(control.geometry.mapping.carets.first?.position)
                XCTAssertEqual(moved.x, origin.x + axis.x * distance, accuracy: 0.001)
                XCTAssertEqual(moved.y, origin.y + axis.y * distance, accuracy: 0.001)
            }
        }

        let curved = try scene("""
        <defs><path id="guide" d="M20 70H380"/></defs>
        <text><textPath href="#guide" baseline-shift="3">A<tspan baseline-shift="2">B</tspan>C</textPath></text>
        """)
        XCTAssertEqual(layouts(curved).compactMap { $0.geometry.mapping.carets.first?.position.y }, [67, 65, 67])
    }

    func testHorizontalAlignmentBaselinesUseTheSelectedFontMetrics() throws {
        for (keyword, expectedY) in [("after-edge", 96.0), ("text-after-edge", 96), ("text-bottom", 96),
                                     ("ideographic", 96), ("text-top", 116), ("middle", 106),
                                     ("central", 106), ("mathematical", 108), ("alphabetic", 100)] {
            let result = try scene("""
            <g dominant-baseline="middle"><text x="20" y="100" font-size="20"
              style="alignment-baseline: \(keyword)">A</text></g>
            """, provider: NativeVerticalText())
            let layout = try XCTUnwrap(layouts(result).first)
            let caret = try XCTUnwrap(layout.geometry.mapping.carets.first?.position)
            XCTAssertEqual(caret.x, 20, accuracy: 0.001)
            XCTAssertEqual(caret.y, expectedY, accuracy: 0.001, keyword)
            XCTAssertNotNil(result.hitTest(.init(x: 22, y: expectedY - 1))?.text)
        }
        let path = try scene("""
        <text font-size="20"><textPath path="M20 100H160" alignment-baseline="after-edge"
          baseline-shift="3">A</textPath></text>
        """, provider: NativeVerticalText())
        let caret = try XCTUnwrap(layouts(path).first?.geometry.mapping.carets.first?.position)
        XCTAssertEqual(caret.x, 20, accuracy: 0.001)
        XCTAssertEqual(caret.y, 93, accuracy: 0.001)
    }

    func testLegacyDominantBaselineRescalesAndUsesTheEnclosingScript() throws {
        let parts = layouts(try scene("""
        <text x="20" y="100" font-size="20" dominant-baseline="text-top">A<tspan
          font-size="40" dominant-baseline="reset-size">B<tspan font-size="50"
          dominant-baseline="no-change">C</tspan></tspan>D</text>
        <text x="20" y="150" font-size="25" dominant-baseline="use-script">A<tspan>कखग</tspan></text>
        <text x="20" y="200" font-size="25" dominant-baseline="use-script">水火</text>
        """, provider: NativeVerticalText()))
        let expected = [116.0, 132, 132, 116, 166, 166, 195]
        XCTAssertEqual(parts.count, expected.count)
        for (part, y) in zip(parts, expected) {
            XCTAssertEqual(try XCTUnwrap(part.geometry.mapping.carets.first?.position.y), y, accuracy: 0.001)
        }
    }

    func testVerticalBaselineFallsBackForFontsWithoutBASE() throws {
        for mode in ["vertical-rl", "vertical-lr"] {
            let drawing = try scene("""
            <text x="120" y="30" font-size="20" writing-mode="\(mode)"
              dominant-baseline="text-top">水A</text>
            """, provider: NativeVerticalText())
            let parts = layouts(drawing)
            XCTAssertEqual(parts.count, 2)
            for (part, target) in zip(parts, [Point2D(x: 110, y: 30), Point2D(x: 104, y: 50)]) {
                let caret = try XCTUnwrap(part.geometry.mapping.carets.first?.position)
                XCTAssertEqual(caret.x, target.x, accuracy: 0.001)
                XCTAssertEqual(caret.y, target.y, accuracy: 0.001)
            }
        }
        let path = try scene("""
        <text y="20" font-size="20" writing-mode="vertical-rl"><textPath path="M40 100H200"
          alignment-baseline="text-bottom" baseline-shift="3">水</textPath></text>
        """, provider: NativeVerticalText())
        let caret = try XCTUnwrap(layouts(path).first?.geometry.mapping.carets.first?.position)
        XCTAssertEqual(caret.x, 60, accuracy: 0.001)
        XCTAssertEqual(caret.y, 87, accuracy: 0.001)
    }

    func testVerticalTextLengthUsesNativeAdvancesAcrossUprightAndSidewaysRuns() throws {
        let parts = layouts(try scene("""
        <text x="120" y="100" writing-mode="vertical-rl" text-anchor="middle" textLength="140"
              lengthAdjust="spacingAndGlyphs">水A木乙</text>
        """, provider: NativeVerticalText()))
        XCTAssertEqual(parts.count, 3)
        for ((part, start), end) in zip(zip(parts, [30.0, 70, 90]), [70.0, 90, 170]) {
            let positions = part.geometry.mapping.carets.map(\.position.y)
            XCTAssertEqual(try XCTUnwrap(positions.min()), start, accuracy: 0.001)
            XCTAssertEqual(try XCTUnwrap(positions.max()), end, accuracy: 0.001)
        }
        let last = try XCTUnwrap(parts.last)
        XCTAssertEqual(last.text.runs.count, 2)
        for (index, run) in last.text.runs.enumerated() {
            let glyph = try XCTUnwrap(run.glyphs.first)
            let origin = try Geometry64.compose(run.runToUser,
                .init(a: 1, b: 0, c: 0, d: 1, tx: glyph.position.x, ty: glyph.position.y))
            XCTAssertEqual(origin.tx, 116, accuracy: 0.001)
            XCTAssertEqual(origin.ty, 102 + Double(index) * 40, accuracy: 0.001)
        }
    }

    func testTextLengthScalesVerticalAndPathAdvances() throws {
        let vertical = try scene("""
        <text x="50" y="20" writing-mode="tb" textLength="50%" lengthAdjust="spacingAndGlyphs">ABC</text>
        """)
        let natural = try scene("<text x='50' y='20' writing-mode='tb'>ABC</text>")
        let verticalCarets = try XCTUnwrap(layouts(vertical).first).geometry.mapping.carets.map(\.position)
        let naturalCarets = try XCTUnwrap(layouts(natural).first).geometry.mapping.carets.map(\.position)
        XCTAssertEqual(verticalCarets.count, naturalCarets.count)
        for (adjusted, original) in zip(verticalCarets, naturalCarets) {
            XCTAssertEqual(adjusted.x, original.x, accuracy: 0.01)
        }
        XCTAssertEqual(try XCTUnwrap(verticalCarets.map(\.y).min()), 20, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(verticalCarets.map(\.y).max()), 140, accuracy: 0.01)

        let path = try scene("""
        <defs><path id="guide" d="M10 40H210"/></defs>
        <text><textPath href="#guide" textLength="80" startOffset="10" lengthAdjust="spacingAndGlyphs">ABC</textPath></text>
        """)
        let pathCarets = try XCTUnwrap(layouts(path).first).geometry.mapping.carets.map(\.position.x)
        XCTAssertEqual(try XCTUnwrap(pathCarets.min()), 20, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(pathCarets.max()), 100, accuracy: 0.01)
    }

    func testVerticalTextLengthUsesTheSameExAsPositionLists() throws {
        let units = try scene("""
        <text x="4em" y="2ex" font-size="20" font-size-adjust=".3" writing-mode="tb"
              textLength="calc(25% + 5ex)" lengthAdjust="spacingAndGlyphs">ABC</text>
        """, provider: NativeVerticalText())
        let explicit = try scene("""
        <text x="80" y="12" font-size="20" font-size-adjust=".3" writing-mode="tb"
              textLength="90" lengthAdjust="spacingAndGlyphs">ABC</text>
        """, provider: NativeVerticalText())
        let relativeLayout = try XCTUnwrap(layouts(units).first)
        let absoluteLayout = try XCTUnwrap(layouts(explicit).first)
        // 25% of 240 is 60. The adjusted x-height is 0.3 × 20 = 6.
        let positions = relativeLayout.geometry.mapping.carets.map(\.position)
        XCTAssertEqual(positions, absoluteLayout.geometry.mapping.carets.map(\.position))
        XCTAssertEqual(try XCTUnwrap(positions.map(\.y).min()), 12, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(positions.map(\.y).max()), 102, accuracy: 1e-8)
        XCTAssertEqual(relativeLayout.text.runs.map(\.runToUser), absoluteLayout.text.runs.map(\.runToUser))
    }

    func testTextViewportUnitsUseInitialViewportAndComputedAxis() throws {
        for (mode, x, length) in [("horizontal-tb", 44.8, 65.0), ("vertical-rl", 32, 39)] {
            func carets(_ attributes: String) throws -> [Point2D] {
                let drawing = try scene("""
                <svg x="20" y="10" width="200" height="120" viewBox="0 0 100 60">
                  <text writing-mode="\(mode)" font-size="12" lengthAdjust="spacingAndGlyphs" \(attributes)>水木</text>
                </svg>
                """, provider: NativeVerticalText())
                return try XCTUnwrap(layouts(drawing).first).geometry.mapping.carets.map(\.position)
            }
            // Viewport units use 400 × 240, while percentages use 100 × 60.
            let actual = try carets(#"x="10vi" y="25%" dx="2vb" dy="5vh" textLength="calc(25% + 10vi)""#)
            let expected = try carets("x=\"\(x)\" y=\"27\" textLength=\"\(length)\"")
            XCTAssertEqual(actual.count, expected.count, mode)
            for (a, b) in zip(actual, expected) {
                XCTAssertEqual(a.x, b.x, accuracy: 1e-8, mode)
                XCTAssertEqual(a.y, b.y, accuracy: 1e-8, mode)
            }
        }
    }

    func testRootRelativeBaselineAndSpacing() throws {
        let xml = """
        <svg width="200" height="160" font-size="20">
          <g font-size="40">
            <text x="8" y="46"><tspan baseline-shift="1rem">AB</tspan>C</text>
            <text x="8" y="58" letter-spacing="calc(.5em - .5rem)">AB</text>
            <text x="8" y="90"><tspan word-spacing="1rem">A B</tspan></text>
            <text x="8" y="122" kerning=".5rem">AB</text>
          </g>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let drawing = try doc.scene(text: NativeVerticalText())
        let runs = layouts(drawing).flatMap(\.text.runs)
        let xs: [Double] = runs.flatMap { run in run.glyphs.map { run.runToUser.tx + $0.position.x } }
        let ys: [Double] = runs.flatMap { run in run.glyphs.map { run.runToUser.ty + $0.position.y } }
        // Split the 20-unit word spacing evenly around the space glyph.
        XCTAssertEqual(xs, [8, 18, 28, 8, 28, 8, 28, 48, 8, 28])
        XCTAssertEqual(ys, [26, 26, 46, 58, 58, 90, 90, 90, 122, 122])
    }

    func testPositionFontUnits() throws {
        let xml = """
        <svg width="200" height="160" font-size="20">
          <g font-size="40">
            <text x="1rem" y="calc(1rem + 6px)">AB</text>
            <text x="8" y="58"><tspan dx="0 1rem">AB</tspan></text>
            <text x="8" y="70" dx="calc(.5em - .5rem)" dy="1rem">AB</text>
            <text x="2ch" y="2cap">A</text>
          </g>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let drawing = try doc.scene(text: NativeVerticalText())
        let runs = layouts(drawing).flatMap(\.text.runs)
        let xs: [Double] = runs.flatMap { run in run.glyphs.map { run.runToUser.tx + $0.position.x } }
        let ys: [Double] = runs.flatMap { run in run.glyphs.map { run.runToUser.ty + $0.position.y } }
        XCTAssertEqual(xs, [20, 30, 8, 38, 18, 28, 20])
        XCTAssertEqual(ys, [26, 26, 58, 58, 90, 90, 56])
    }

    func testTextLengthUsesDeclaredRootAndFontMetrics() throws {
        let xml = """
        <svg width="200" height="160" font-size="20">
          <g font-size="40">
            <text x="8" y="30" textLength="3rem">AB</text>
            <text x="8" y="60" textLength="4ch">AB</text>
            <text x="8" y="90"><tspan textLength="2cap">AB</tspan></text>
            <text x="8" y="120" textLength="calc(10% + 1rem)" lengthAdjust="spacingAndGlyphs">AB</text>
          </g>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let drawing = try doc.scene(text: NativeVerticalText())
        // Root 20, zero advance 10, cap height 0.7 × 40, viewport width 200.
        let ends = try layouts(drawing).map { layout in
            try XCTUnwrap(layout.geometry.mapping.carets.map(\.position.x).max())
        }
        XCTAssertEqual(ends, [68, 48, 64, 48])
    }

    func testHebrewOutlineDirectionAndSourceRanges() throws {
        let svg = """
        <defs><font horiz-adv-x="500"><font-face font-family="Letters" units-per-em="1000"/>
          <glyph unicode="א" d="M0 0V500H200V0Z"/>
          <glyph unicode="ב" horiz-adv-x="700" d="M0 0V500H300V0Z"/>
          <glyph unicode="A" d="M0 0V500H400V0Z"/>
        </font></defs>
        <g font-family="Letters" font-size="20">
          <text x="80" y="30" direction="rtl">אב</text>
          <text x="80" y="60" unicode-bidi="bidi-override" direction="ltr">אב</text>
          <text x="80" y="90">Aאב</text>
        </g>
        """
        let rows = layouts(try scene(svg))
        XCTAssertEqual(rows.map { $0.text.runs.flatMap(\.glyphs).map(\.id.value) },
                       [[0x5D1, 0x5D0], [0x5D0, 0x5D1], [65, 0x5D1, 0x5D0]])
        XCTAssertEqual(rows.map { $0.geometry.mapping.clusters.map { $0.source.bounds.lowerBound } },
                       [[1, 0], [0, 1], [0, 2, 1]])
        XCTAssertEqual(rows.first?.text.runs.flatMap(\.glyphs).map(\.advance.x), [14, 10])
    }

    func testOutlineKerningRangeAndBudget() throws {
        let xml = """
        <svg width="100" height="50">
          <defs><font horiz-adv-x="500"><font-face font-family="Range" units-per-em="1000"/>
            <glyph unicode="A" glyph-name="a, alias" d="M0 0V500H200V0Z"/>
            <glyph unicode="B" glyph-name="b" d="M0 0V500H200V0Z"/>
            <hkern g1="alias" u2="B" k="100"/>
            <hkern u1="U+0000-10FFFF" u2="U+0041-0042" k="50"/>
          </font></defs>
          <text font-family="Range" font-size="40" y="30">ABA</text>
        </svg>
        """
        func build(_ visits: Int) throws -> SVGScene {
            let doc = try SVGDocument(data: Data(xml.utf8), source: "range.svg", limits: SVGLimits(visits: visits))
            return try doc.scene(text: SVGHarfBuzzProvider())
        }
        let runs = layouts(try build(512)).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x }, [16, 18, 20])
        XCTAssertThrowsError(try build(100)) { error in
            guard case SVGError.limitExceeded = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testInlineOutlineKerningBoundaries() throws {
        let drawing = try scene("""
        <g font-family="SpanPairs" font-size="40">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="SpanPairs" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H200V0Z"/>
              <glyph unicode="B" d="M0 0V500H200V0Z"/>
              <hkern u1="A" u2="B" k="100"/>
            </font>
          </defs>
          <text x="10" y="30">A<tspan x="60">B</tspan></text>
          <text x="10" y="60">A<tspan font-size="20">B</tspan></text>
          <text x="10" y="90" textLength="72" lengthAdjust="spacingAndGlyphs">A<tspan fill="red">B</tspan></text>
          <text x="10" y="120"><tspan baseline-shift="baseline">A</tspan>B</text>
          <text x="10" y="150">A<tspan dy="5">B</tspan></text>
        </g>
        """)
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x }, [20, 20, 20, 10, 16, 20, 20, 20, 20, 20])
        XCTAssertEqual(runs.map { $0.runToUser.a }, [1, 1, 1, 1, 2, 2, 1, 1, 1, 1])
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [10, 60, 10, 30, 10, 42, 10, 30, 10, 30])
    }

    func testInlineOutlineKerning() throws {
        let drawing = try scene("""
        <g font-family="SpanPairs" font-size="40" text-anchor="middle" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="SpanPairs" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H200V0Z"/>
              <glyph unicode="B" d="M0 0V500H200V0Z"/>
              <hkern u1="A" u2="B" k="100"/>
              <hkern u1="B" u2="A" k="-100"/>
            </font>
          </defs>
          <text x="48" y="26">A<tspan fill="red">B</tspan></text>
          <text x="48" y="58"><tspan fill="red">B</tspan>A</text>
          <text x="48" y="90">A<tspan fill="red" kerning="0">B</tspan></text>
        </g>
        """)
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x }, [16, 20, 24, 20, 20, 20])
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [30, 46, 26, 50, 28, 48])
    }

    func testFontKerningCascade() throws {
        let drawing = try scene("""
        <g font-family="Pairs" font-size="40" font-kerning="none">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Pairs" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H200V0Z"/>
              <glyph unicode="B" d="M0 0V500H200V0Z"/>
              <hkern u1="A" u2="B" k="100"/>
            </font>
          </defs>
          <text y="30">AB</text>
          <text y="60"><tspan font-kerning="normal">AB</tspan></text>
          <text y="90" style="font-kerning:auto">AB</text>
          <text y="120" style="font-kerning:none; font-kerning:bad">AB</text>
          <text y="150" style="font-feature-settings:'kern' 1">AB</text>
          <text y="180" kerning="0" font-kerning="normal">AB</text>
          <text y="210">A<tspan fill="red">B</tspan></text>
        </g>
        """)
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x },
                       [20, 20, 16, 20, 16, 20, 20, 20, 16, 20, 20, 20, 20, 20])
    }

    func testOutlineKerningSelectors() throws {
        let drawing = try scene("""
        <g font-family="Pairs" font-size="40" text-anchor="middle" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Pairs" units-per-em="1000"/>
              <glyph unicode="A" glyph-name="a" d="M0 0V500H200V0Z"/>
              <glyph unicode="B" glyph-name="b" d="M0 0V500H200V0Z"/>
              <glyph unicode="C" glyph-name="c" d="M0 0V500H200V0Z"/>
              <hkern u1="A, C" u2="U+0042" k="100"/>
              <hkern g1="b, c" g2="a, c" k="-100"/>
            </font>
          </defs>
          <text x="48" y="26">AB</text>
          <text x="48" y="58">BC</text>
          <text x="48" y="90" style="font-feature-settings:'kern' 0">CB</text>
        </g>
        """)
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x }, [16, 20, 24, 20, 20, 20])
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [30, 46, 26, 50, 28, 48])
    }

    func testOutlineFontStretch() throws {
        let drawing = try scene("""
        <g font-family="Widths" font-size="40" text-anchor="middle" fill="blue" fill-opacity=".5">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Widths" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H400V0Z"/></font>
            <font horiz-adv-x="300"><font-face font-family="Widths" font-stretch="condensed" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H200V0Z"/></font>
            <font horiz-adv-x="700"><font-face font-family="Widths" font-stretch="expanded" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H600V0Z"/></font>
            <text id="wide" x="48" y="90">A</text>
          </defs>
          <text x="48" y="26">A</text>
          <text x="48" y="58" font-stretch="semi-condensed" font-weight="bold">A</text>
          <use href="#wide" style="font-stretch:112.5%"/>
        </g>
        """)
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x }, [20, 12, 28])
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [38, 42, 34])
        XCTAssertEqual(Set(runs.map { $0.font }).count, 3)
    }

    func testRootLigatureFeatures() throws {
        let drawing = try scene("""
        <g font-family="Boxes" font-size="40" text-anchor="middle">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
              <glyph unicode="AA" horiz-adv-x="800" d="M0 0V500H800V0Z"/>
            </font>
            <text id="pair" x="48" y="58">AA</text>
          </defs>
          <style>.split { font-variant-ligatures: no-common-ligatures }</style>
          <text class="split" x="48" y="26">AA</text>
          <use href="#pair" style="font-variant-ligatures:none"/>
          <text class="split" x="48" y="90"><tspan style="font-variant-ligatures:normal">AA</tspan></text>
          <text class="split" x="48" y="122" style="font-feature-settings:'liga' 1">AA</text>
          <text class="split" x="48" y="154" style="font-variant-ligatures:bogus">AA</text>
        </g>
        """)
        let lines = layouts(drawing)
        XCTAssertEqual(lines.map { $0.geometry.mapping.clusters.count }, [2, 2, 1, 1, 2])
        let runs = lines.flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [28, 48, 28, 48, 32, 32, 28, 48])
        XCTAssertEqual(runs.map { $0.glyphs[0].advance.x }, [20, 20, 20, 20, 32, 32, 20, 20])
    }

    func testInlineLineHeightLengths() throws {
        let drawing = try scene("""
        <g font-family="Boxes" font-size="40">
          <defs>
            <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
              <glyph unicode="A" d="M0 0V500H300V0Z"/>
            </font>
            <text id="pair" x=".5lh" y="90" letter-spacing=".25lh">AA</text>
          </defs>
          <g font-size="20" line-height="2">
            <text x=".25lh" y="36" font-size="40"><tspan baseline-shift=".125lh">AA</tspan></text>
          </g>
          <text x="8" y="68"><tspan line-height="50px" baseline-shift=".2lh" textLength="1.2lh">AA</tspan></text>
          <use href="#pair" line-height="32px"/>
        </g>
        """)
        // The unitless multiplier follows the child's size. Absolute heights
        // on the span and use instance stay at 50 and 32 respectively.
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [20, 40, 8, 48, 16, 44])
        XCTAssertEqual(runs.map { $0.runToUser.ty }, [26, 26, 58, 58, 90, 90])
    }

    func testReferencedGuideTransformOrigin() throws {
        let drawing = try scene("""
        <defs>
          <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/>
          </font>
          <g font-size="16">
            <path id="a" d="M24 26H64" transform="scale(2 1)" transform-box="fill-box"
                  transform-origin="center" pathLength="40"/>
            <line id="b" x1="26" x2="66" y1="58" y2="58" transform="scale(2 1)" transform-origin="12% 0"/>
            <path id="c" d="M20 90H60" transform="scale(2 1)" transform-box="stroke-box"
                  stroke="black" stroke-width=".5em" stroke-linecap="square"/>
            <path id="d" d="M20 122H60" transform="scale(2 1)" transform-origin="1em 0"/>
          </g>
        </defs>
        <g font-size="40" font-family="Boxes">
          <text><textPath href="#a" startOffset="10">AA</textPath></text>
          <text><textPath href="#b" startOffset="25%">A</textPath></text>
          <text><textPath href="#c" startOffset="20">A</textPath></text>
          <text><textPath href="#d">A</textPath></text>
        </g>
        """)
        // Scaling x about p gives 2x-p. The pivots are 44, 48, 16 and 16.
        let runs = layouts(drawing).flatMap(\.text.runs)
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [24, 44, 24, 44, 24])
        XCTAssertEqual(runs.map { $0.runToUser.ty }, [26, 26, 58, 90, 122])
    }

    func testCalibratedPathOffset() throws {
        let drawing = try scene("""
        <defs>
          <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/>
          </font>
          <path id="rail" pathLength="40" d="M4 26H84"/>
          <line id="line" pathLength="160" x1="4" x2="84" y1="58" y2="58"/>
          <path id="zero" pathLength="0" d="M4 90H84"/>
          <path id="css" pathLength="40" style="path-length: 20px" d="M4 42H84"/>
          <path id="invalid" pathLength="-10" d="M4 122H84"/>
        </defs>
        <g font-family="Boxes" font-size="40">
          <text><textPath href="#rail" startOffset="10">AA</textPath></text>
          <text><textPath href="#rail" startOffset="25%">A</textPath></text>
          <text><textPath href="#rail" startOffset="calc(25% + .25em)">A</textPath></text>
          <text><textPath href="#line" startOffset="40px">A</textPath></text>
          <text><textPath href="#zero" startOffset="1">A</textPath></text>
          <text><textPath href="#zero" startOffset="0">A</textPath></text>
          <text><textPath href="#zero" startOffset="50%">A</textPath></text>
          <text><textPath href="#invalid" startOffset="10">A</textPath></text>
          <text><textPath href="#css" startOffset="10">A</textPath></text>
        </g>
        """)
        let origins = layouts(drawing).flatMap(\.text.runs).map { $0.runToUser.tx + $0.glyphs[0].position.x }
        // Only the starting distance changes. The second glyph advances 20.
        XCTAssertEqual(origins, [24, 44, 24, 44, 24, 4, 44, 14, 44])
    }

    func testTextPathOffsetUsesGuideFontAndMeasuredLength() throws {
        let drawing = try scene("""
        <defs>
          <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/>
          </font>
          <path id="rail" d="M4 26H84"/>
        </defs>
        <g font-family="Boxes" font-size="40">
          <text><textPath href="#rail" startOffset=".5em">AA</textPath></text>
          <text><textPath path="M4 58H84" font-size="24" startOffset="calc(25% + .5em)"><tspan font-size="40" dx="calc(1em - 36px), -4">AA</tspan></textPath></text>
          <text><textPath path="M4 90H84" font-size="32" startOffset="calc(75% - .5em)"><tspan font-size="40">AA</tspan></textPath></text>
        </g>
        """)
        let origins: [Double] = layouts(drawing).flatMap(\.text.runs).flatMap { run in
            run.glyphs.map { run.runToUser.tx + $0.position.x }
        }
        // All guides start at 4 and span 80. Only the glyphs share size 40.
        XCTAssertEqual(origins, [24, 44, 40, 56, 48, 68])
    }

    func testPathOffsetSeparatesRootAndLocalFontSizes() throws {
        let xml = """
        <svg width="200" height="100" font-size="20">
          <text font-size="40"><textPath path="M10 40H170" startOffset="calc(25% + 1rem + .5em)">A</textPath></text>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let drawing = try doc.scene(text: NativeVerticalText())
        let first = try XCTUnwrap(layouts(drawing).first?.geometry.mapping.carets.first)
        XCTAssertEqual(first.position.x, 10 + 40 + 20 + 20, accuracy: 1e-8)
    }

    func testTextPathViewportOffsetUsesInitialViewportAndPathPercentage() throws {
        for (mode, x) in [("horizontal-tb", 70.0), ("vertical-rl", 62)] {
            let drawing = try scene("""
            <svg width="200" height="120" viewBox="0 0 100 60">
              <text writing-mode="\(mode)" font-size="12"><textPath path="M10 30H90"
                startOffset="calc(50% + 5vi)">A</textPath></text>
            </svg>
            """, provider: NativeVerticalText())
            // Half of the path is 40. The 5vi component is 20 or 12.
            let first = try XCTUnwrap(layouts(drawing).first?.geometry.mapping.carets.first)
            XCTAssertEqual(first.position.x, x, accuracy: 1e-8, mode)
        }
    }

    func testInvalidTextLengthAndSingleClusterSpacingKeepNaturalAdvance() throws {
        let natural = try scene("<text x='20' y='40' font-size='20'>A</text>")
        let carets = try XCTUnwrap(layouts(natural).first).geometry.mapping.carets.map(\.position)
        for length in ["-50", "inherit", "nonsense", "0", "200"] {
            let drawing = try scene("<text x='20' y='40' font-size='20' textLength='\(length)'>A</text>")
            XCTAssertEqual(try XCTUnwrap(layouts(drawing).first).geometry.mapping.carets.map(\.position), carets)
        }
        let collapsed = try scene("<text y='40' textLength='0' lengthAdjust='spacingAndGlyphs'>ABC</text>")
        XCTAssertTrue(layouts(collapsed).isEmpty)
    }

    func testMixedTextFallbackAndSelection() throws {
        let result = try scene("""
        <g transform="translate(30 10)"><a href="#book">
          <text x="10" y="45" font-family="Helvetica" font-size="24">  A<tspan fill="red">中文</tspan>B  </text>
        </a></g>
        """)
        let parts = layouts(result)
        XCTAssertEqual(parts.count, 3)
        let map = try XCTUnwrap(parts.first?.geometry.mapping.coverage.source)
        XCTAssertEqual(map.text, "A中文B")
        XCTAssertEqual(parts.map { $0.geometry.mapping.coverage.bounds }, [0..<1, 1..<3, 3..<4])
        let fonts = try XCTUnwrap(result.resources.fonts)
        XCTAssertGreaterThanOrEqual(fonts.fonts.count, 2)
        for part in parts {
            XCTAssertTrue(part.geometry.mapping.coverage.source === map)
            for run in part.text.runs {
                XCTAssertEqual(run.fontSize, 24, accuracy: 0.01)
                XCTAssertEqual(run.font.scope, result.resources.scope)
                let glyph = try XCTUnwrap(run.glyphs.first)
                XCTAssertFalse(try XCTUnwrap(fonts.outline(glyph.id, in: run.font)).isEmpty)
            }
        }
        let hit = try XCTUnwrap(result.hitTest(.init(x: 44, y: 48)))
        XCTAssertEqual(hit.link, "#book")
        XCTAssertEqual(hit.text?.sources.first?.bounds, 0..<1)
        let selected = try result.selection(map.range(0..<8, in: .utf8), in: hit.instance)
        XCTAssertEqual(selected.count, 4)
        XCTAssertEqual(try XCTUnwrap(selected.first?.contours.first?.first?.x), 40, accuracy: 0.1)
        XCTAssertNil(result.hitTest(.init(x: 14, y: 38)))
        XCTAssertThrowsError(try result.selection(TextIndexMap("other").range(0..<1, in: .utf8), in: hit.instance))
    }

    func testPathTangentAndOutside() throws {
        let result = try scene("""
        <defs><path id="line" transform="translate(50 0)" d="M10 10V110"/></defs>
        <text font-size="20"><textPath href="#line" startOffset="25%">AB</textPath></text>
        <text><textPath href="#line" startOffset="150%">X</textPath></text>
        """)
        let items = layouts(result)
        XCTAssertEqual(items.count, 1)
        let first = try XCTUnwrap(items.first?.text.runs.first)
        XCTAssertEqual(first.runToUser.a, 0, accuracy: 1e-9)
        XCTAssertEqual(first.runToUser.b, 1, accuracy: 1e-9)
        XCTAssertEqual(first.runToUser.tx, 60, accuracy: 0.01)
        XCTAssertEqual(first.runToUser.ty, 35, accuracy: 0.01)
        let hit = try XCTUnwrap(result.hitTest(.init(x: 64, y: 39)))
        let source = try XCTUnwrap(hit.text?.sources.first)
        let selection = try result.selection(source, in: hit.instance)
        let contour = try XCTUnwrap(selection.first?.contours.first)
        XCTAssertEqual(contour[0].x, contour[1].x, accuracy: 1e-9)
        XCTAssertNil(result.hitTest(.init(x: 64, y: 164)))
    }

    func testAnchorAndRotation() throws {
        let result = try scene("<text x='120' y='50' dx='4' dy='3' rotate='90' text-anchor='middle'>A</text>")
        let run = try XCTUnwrap(layouts(result).first?.text.runs.first)
        let glyph = try XCTUnwrap(run.glyphs.first)
        XCTAssertEqual(run.runToUser.tx + glyph.advance.x / 2, 124, accuracy: 0.01)
        XCTAssertEqual(run.runToUser.ty, 53, accuracy: 0.01)
        XCTAssertEqual(run.runToUser.b, 1, accuracy: 1e-9)
    }

    func testOutlineClipAndCounter() throws {
        let result = try scene("""
        <clipPath id="clip"><text x="10" y="90" font-family="Helvetica" font-size="90" fill="none">O</text></clipPath>
        <rect width="200" height="120" clip-path="url(#clip)"/>
        """)
        let paths = result.definitions.values.flatMap { $0 }.compactMap { cmd -> [PathElement2D]? in
            if case .path(let p, _, _) = cmd { return p }
            return nil
        }
        let box = try PathMeasure(XCTUnwrap(paths.first), tolerance: 0.05).bounds
        XCTAssertGreaterThan(box.size.height, 50)
        let y = box.origin.y + box.size.height / 2
        XCTAssertNil(result.hitTest(.init(x: box.origin.x + box.size.width / 2, y: y)))
        XCTAssertNotNil(result.hitTest(.init(x: box.origin.x + 3, y: y)))
    }

    func testGraphemeWhitespaceAndCaret() throws {
        let result = try scene("<text x='20' y='50' xml:space='preserve'>e\u{301}  X</text>")
        let g = try XCTUnwrap(layouts(result).first?.geometry)
        let map = g.mapping.coverage.source
        XCTAssertEqual(map.text.unicodeScalars.count, 5)
        let mark = try map.range(1..<2, in: .unicodeScalar)
        XCTAssertEqual(try g.selection(mark).first?.range.bounds, 0..<2)
        XCTAssertTrue(try g.carets(at: map.range(1..<1, in: .unicodeScalar)).isEmpty)
        XCTAssertFalse(try g.carets(at: map.range(0..<0, in: .utf8)).isEmpty)
        XCTAssertNil(try g.hitTest(.init(x: 390, y: 200), nearest: false))
        XCTAssertEqual(try g.hitTest(.init(x: 390, y: 200), nearest: true)?.inside, false)
    }

    func testInvalidPathAndProvider() throws {
        XCTAssertThrowsError(try scene("<text><textPath href='#bad'>abc</textPath></text>"))
        XCTAssertThrowsError(try scene("<text><textPath href='out.svg#p'>abc</textPath></text>"))
        struct WrongDomain: SVGTextProvider {
            let layout: SVGTextLayout
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout { layout }
        }
        let other = try XCTUnwrap(layouts(scene("<text>X</text>")).first)
        XCTAssertThrowsError(try scene("<text>X</text>", provider: WrongDomain(layout: other)))
    }
}

/// Models a shaper with HarfBuzz-style TTB positions and no explicit carets.
private struct NativeVerticalText: SVGTextProvider, SVGTextShaper, FontResources {
    let id = FontID(scope: .init(1, 1), instance: .init(1, 2))
    var xHeight = 0.6
    var fonts: Set<FontID> { [id] }

    func face(_ id: FontID) throws -> FontFace {
        try FontFace(id: id, metrics: .init(unitsPerEm: 1000, ascent: 0.8, descent: 0.2, leading: 0,
                                            capHeight: 0.7, xHeight: xHeight))
    }

    func outline(_ glyph: GraphicsCore.GlyphID, in font: FontID) throws -> [PathElement2D]? {
        [.move(.init(x: 0, y: 0)), .line(.init(x: 5, y: 0)), .line(.init(x: 5, y: -6)), .close]
    }

    func bitmap(_ glyph: GraphicsCore.GlyphID, in font: FontID, pixelsPerEm: Double) throws -> GlyphImage {
        throw FontError.invalidResource
    }

    func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
        try request.positioned(shape(request.input, font: request.font))
    }

    func shape(_ input: GraphicsCore.TextRange, font: FontRequest) throws -> TextBlob {
        let vertical = font.orientation != .horizontal
        let advance = vertical ? Point2D(x: 0, y: 20) : Point2D(x: 10, y: 0)
        let glyphs = (0..<input.bounds.count).map { index in
            let position = vertical ? Point2D(x: -4, y: Double(index) * 20 + 6) : Point2D(x: Double(index) * 10, y: 0)
            return PositionedGlyph(id: .init(1), position: position, advance: advance)
        }
        let run = try GlyphRun(font: id, fontSize: font.size, glyphs: glyphs, orientation: font.orientation,
                               runToUser: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0))
        let clusters = try input.bounds.enumerated().map { index, scalar in
            GlyphCluster(source: try input.source.range(scalar..<(scalar + 1), in: input.unit),
                         runIndex: 0, glyphRange: index..<(index + 1))
        }
        return try TextBlob(mapping: TextMapping(runs: [run], coverage: input, clusters: clusters, carets: []), fonts: self)
    }
}

extension TextTests {
    func testAnchoredSpansAndCharacterLists() throws {
        let result = try scene("""
        <text font-size="150%" x="160" y="40" text-anchor="end">A<tspan>B</tspan>C</text>
        <text x="30 90" y="95 120">DE</text>
        """)
        let runs = layouts(result).flatMap(\.text.runs)
        guard runs.count == 5 else { return XCTFail() }
        for run in runs.prefix(3) { XCTAssertEqual(run.fontSize, 24, accuracy: 0.01) }
        XCTAssertEqual(runs[2].runToUser.tx + runs[2].glyphs[0].advance.x, 160, accuracy: 0.1)
        XCTAssertEqual(runs[3].runToUser.tx, 30, accuracy: 0.1)
        XCTAssertEqual(runs[4].runToUser.tx, 90, accuracy: 0.1)
        XCTAssertEqual(runs[4].runToUser.ty, 120, accuracy: 0.1)
    }

    func testLigatureDeltaLength() throws {
        let font = """
        <defs><font horiz-adv-x="5"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H3V5H0Z"/><glyph unicode="AA" horiz-adv-x="5" d="M0 0H3V5H0Z"/>
        </font></defs>
        """
        let reset = try scene(font + """
        <text x="10" y="30" font-size="40" font-family="Boxes"
          dx="0 6 2" dy="0 3 -1">AA<tspan x="80">A</tspan></text>
        """)
        let last = try XCTUnwrap(layouts(reset).last?.text.runs.last)
        XCTAssertEqual(last.runToUser.tx, 82)
        XCTAssertEqual(last.runToUser.ty, 29)
        for (mode, second) in [("spacing", 62.0), ("spacingAndGlyphs", 52.0)] {
            for body in ["AAA", "AA<tspan fill='red'>A</tspan>"] {
                let result = try scene(font + """
                <text x="48" y="30" text-anchor="middle" font-size="40" font-family="Boxes"
                  dx="0 6 2" dy="0 3 -1" textLength="68" lengthAdjust="\(mode)">\(body)</text>
                """)
                let lines = layouts(result)
                XCTAssertEqual(lines.flatMap { $0.geometry.mapping.clusters.map(\.source.bounds) }, [0..<2, 2..<3])
                let runs = lines.flatMap { $0.text.runs }
                let origins = runs.map { $0.runToUser.tx + $0.runToUser.a * $0.glyphs[0].position.x }
                XCTAssertEqual(origins, [14, second], "\(mode) \(body)")
                XCTAssertEqual(runs.map { $0.runToUser.ty }, [30, 32], "\(mode) \(body)")
            }
        }
    }

    func testInheritedXMLSpace() throws {
        func collected(_ body: String) throws -> String {
            try XCTUnwrap(layouts(scene(body)).first).geometry.mapping.coverage.source.text
        }
        let text = "<text y='48'> A&#9; B </text>"
        XCTAssertEqual(try collected("<g xml:space='preserve'><g>\(text)</g></g>"), " A  B ")
        XCTAssertEqual(try collected("<g xml:space='preserve'><g xml:space='default'>\(text)</g></g>"), "A B")
        XCTAssertEqual(try collected("""
        <g xml:space="preserve"><text y="48"> A<tspan xml:space="default">  B</tspan>  C </text></g>
        """), " A B  C ")
        let defs = "<defs xml:space='preserve'><text id='pair' y='48'> A  B </text></defs>"
        XCTAssertEqual(try collected(defs + "<use href='#pair'/>"), "A B")
        XCTAssertEqual(try collected(defs + "<use href='#pair' xml:space='preserve'/>"), " A  B ")
    }

    func testRTLAnchorExcludesVisualLeadingDelta() throws {
        for body in ["בבב", "ב<tspan fill='red'>ב</tspan>ב"] {
            for length in ["", "textLength='72'"] {
                let lines = try layouts(scene("""
                <text direction="rtl" font-size="24" x="100" y="48" dx="-3 6 9"
                      text-anchor="middle" \(length)>\(body)</text>
                """))
                let runs = lines.flatMap { $0.text.runs }
                let positions = runs.flatMap { run in run.glyphs.map { run.runToUser.tx + $0.position.x } }.sorted()
                let width = try XCTUnwrap(runs.first?.glyphs.first).advance.x
                // Visual order is 2, 1, 0. The leading 9 shifts the origin.
                // Only the internal gaps of 6 and -3 contribute to length.
                let extent = length.isEmpty ? 3 * width + 3 : 72
                let gap = (extent - 3 * width - 3) / 2
                let start = 109 - extent / 2
                let expected = [start, start + width + gap + 6, start + extent - width]
                XCTAssertEqual(positions.count, 3)
                for (x, target) in zip(positions, expected) {
                    XCTAssertEqual(x, target, accuracy: 1e-8, "\(body) \(length)")
                }
            }
        }
    }

    func testArabicMarkRetainsShapingOffset() throws {
        let text = "اللّغة"
        let provider = SVGHarfBuzzProvider()
        let input = try TextIndexMap(text).range(0..<text.unicodeScalars.count, in: .unicodeScalar)
        let font = try FontRequest(descriptor: FontDescriptor(families: ["Geeza Pro"]), size: 48,
                                   style: .normal, language: "ar", script: nil,
                                   features: FontFeatures([:]), orientation: .horizontal)
        let raw = try provider.shape(input, font: font)
        let glyphs = raw.runs.flatMap(\.glyphs)
        let mapping = try XCTUnwrap(raw.mapping)
        XCTAssertTrue(mapping.clusters.contains { $0.source.bounds.count > 1 })
        let left = 240 - glyphs.reduce(0.0) { $0 + $1.advance.x }
        for body in [text, "ا<tspan fill='blue'>للّ</tspan>غة"] {
            let result = try layouts(scene("""
            <text direction="rtl" xml:lang="ar" font-family="Geeza Pro" font-size="48" x="240" y="80">\(body)</text>
            """, provider: provider))
            let runs = result.reversed().flatMap { $0.text.runs }
            let origins = runs.flatMap { run in run.glyphs.map { run.runToUser.tx + $0.position.x } }
            XCTAssertEqual(runs.flatMap(\.glyphs).map(\.id), glyphs.map(\.id))
            for (x, glyph) in zip(origins, glyphs) {
                XCTAssertEqual(x, left + glyph.position.x, accuracy: 1e-8)
            }
            let stops = result.flatMap { $0.geometry.mapping.carets }
            XCTAssertEqual(stops.count, mapping.carets.count)
            for caret in mapping.carets {
                let stop = try XCTUnwrap(stops.first {
                    $0.point.bounds == caret.point.bounds && $0.affinity == caret.affinity
                })
                XCTAssertEqual(stop.position.x, left + caret.position.x, accuracy: 1e-8)
            }
        }
    }

    func testArabicJoiningKeepsExplicitAlternateGlyph() throws {
        let parts = try layouts(scene("""
        <defs><font horiz-adv-x="5"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph id="box" horiz-adv-x="6" d="M0 0H4V8H0Z"/>
        </font></defs>
        <text direction="rtl" x="150" y="50" font-size="20">ب<altGlyph href="#box">ب</altGlyph>ب</text>
        """))
        let alternate = try XCTUnwrap(parts.first { $0.geometry.mapping.coverage.bounds == 1..<2 })
        let glyph = try XCTUnwrap(alternate.text.runs.first?.glyphs.first)
        XCTAssertEqual(glyph.advance.x, 12, accuracy: 1e-8)
    }

    func testArabicJoiningAcrossPaintAndNestedSpans() throws {
        func line(_ body: String) throws -> [SVGTextLayout] {
            try layouts(scene("""
            <text direction="rtl" font-family="Geeza Pro" x="250" y="60" font-size="36">\(body)</text>
            """))
        }
        func glyphs(_ layouts: [SVGTextLayout]) -> [PositionedGlyph] {
            layouts.flatMap { $0.text.runs }.flatMap { run in
                run.glyphs.map { PositionedGlyph(id: $0.id, position: Point2D(x: run.runToUser.tx + $0.position.x, y: run.runToUser.ty + $0.position.y),
                                                 advance: $0.advance) }
            }.sorted { $0.position.x < $1.position.x }
        }
        for (word, markup) in [
            ("ببب", "ب<tspan fill='red'>ب</tspan>ب"),
            ("ببَب", "ب<tspan fill='blue'>ب<tspan fill='red'>َ</tspan></tspan>ب"),
            ("ب\u{200D}ب", "ب\u{200D}<tspan fill='blue'>ب</tspan>"),
            ("سلام", "س<tspan fill='green'>ل<tspan fill='red'>ا</tspan></tspan>م"),
            ("ب\u{200C}ب", "ب\u{200C}<tspan fill='blue'>ب</tspan>")
        ] {
            let reference = glyphs(try line(word))
            let styled = try line(markup)
            let actual = glyphs(styled)
            XCTAssertEqual(actual.map(\.id), reference.map(\.id), word)
            XCTAssertEqual(actual.map(\.advance), reference.map(\.advance), word)
            for (a, b) in zip(actual, reference) { XCTAssertEqual(a.position.x, b.position.x, accuracy: 1e-8) }
            if word == "سلام" {
                XCTAssertEqual(reference.count, 3)
                XCTAssertEqual(styled.map { $0.geometry.mapping.coverage.bounds }, [0..<1, 1..<3, 3..<4])
            }
        }
        let sized = try line("ب<tspan font-size='24'>ب</tspan>ب")
        XCTAssertEqual(glyphs(sized).map(\.id), glyphs(try line("ببب")).map(\.id))
        XCTAssertEqual(sized.map { $0.text.runs[0].fontSize }, [36, 24, 36])
        let split = try line("ل<tspan font-size='24'>ا</tspan>")
        XCTAssertEqual(split.map { $0.geometry.mapping.coverage.bounds }, [0..<1, 1..<2])
        XCTAssertEqual(split.map { $0.text.runs[0].fontSize }, [36, 24])
        let isolated = try line("ب<tspan x='120'>ب</tspan>")
        let single = try XCTUnwrap(glyphs(line("ب")).first)
        XCTAssertEqual(glyphs(isolated).map(\.id), [single.id, single.id])
    }

    func testVisualKerningAcrossBidiControls() throws {
        let file = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental/Arial.ttf")
        guard FileManager.default.fileExists(atPath: file.path) else { throw XCTSkip("Requires Arial") }
        let provider = try SVGHarfBuzzProvider(fontFiles: [file])
        func positions(_ string: String, _ direction: String, _ kern: String) throws -> [Double] {
            let drawing = try scene("""
            <text x="200" y="60" text-anchor="middle" font-family="Arial" font-size="24"
              direction="\(direction)" font-kerning="\(kern)">\(string)</text>
            """, provider: provider)
            let mapping = try XCTUnwrap(layouts(drawing).first?.geometry.mapping)
            XCTAssertEqual(mapping.coverage.source.text, string)
            XCTAssertEqual(mapping.clusters.map { $0.source.bounds.lowerBound }.sorted(),
                           Array(0..<string.unicodeScalars.count))
            return mapping.runs.flatMap { run in
                run.glyphs.filter { $0.advance.x != 0 }.map { run.runToUser.tx + $0.position.x }
            }
        }
        for kern in ["normal", "none"] {
            for (source, direction, visual) in [
                ("Start \u{202B}Anchor\u{202C}", "ltr", "Start Anchor"),
                ("Start \u{202E}Anchor\u{202C}", "rtl", "rohcnA Start"),
                ("A\u{202B}V\u{202C}", "ltr", "AV")
            ] {
                let expected = try positions(visual, "ltr", kern)
                XCTAssertEqual(expected.count, visual.count)
                XCTAssertEqual(try positions(source, direction, kern), expected, source)
            }
        }
        XCTAssertNotEqual(try positions("AV", "ltr", "normal"), try positions("AV", "ltr", "none"))
    }

    func testBidiTrackingFollowsVisualGaps() throws {
        func origins(_ text: String) throws -> [Double] {
            try layouts(scene(text)).flatMap { layout in
                layout.text.runs.flatMap { run in run.glyphs.map { run.runToUser.tx + $0.position.x } }
            }.sorted()
        }
        let actual = try origins("""
        <text x="180" y="50" direction="rtl" text-anchor="middle">א<tspan letter-spacing="8">ב</tspan>ג</text>
        """)
        let control = try origins("""
        <text x="180" y="50" unicode-bidi="bidi-override" text-anchor="middle">ג<tspan letter-spacing="8">ב</tspan>א</text>
        """)
        XCTAssertEqual(actual.count, 3)
        XCTAssertEqual(control.count, 3)
        for (x, y) in zip(actual, control) { XCTAssertEqual(x, y, accuracy: 1e-8) }

        let adjusted = try origins("""
        <text x="180" y="50" direction="rtl" text-anchor="middle" textLength="90">א<tspan
          textLength="40">ב<tspan fill="green">ג</tspan></tspan>ד</text>
        """)
        let explicit = try origins("""
        <text x="180" y="50" unicode-bidi="bidi-override" text-anchor="middle" textLength="90">ד<tspan
          textLength="40"><tspan fill="green">ג</tspan>ב</tspan>א</text>
        """)
        XCTAssertEqual(adjusted.count, 4)
        XCTAssertEqual(explicit.count, 4)
        for (x, y) in zip(adjusted, explicit) { XCTAssertEqual(x, y, accuracy: 1e-8) }
    }

    func testBidiAcrossStyledSpans() throws {
        func order(_ body: String) throws -> [Int] {
            let result = try layouts(scene(body))
            return result.flatMap { layout in
                layout.geometry.mapping.clusters.map { cluster in
                    (cluster.source.bounds.lowerBound, layout.text.runs[cluster.runIndex].runToUser.tx)
                }
            }.sorted { $0.1 < $1.1 }.map { $0.0 }
        }
        XCTAssertEqual(try order("""
        <text x="190" y="50" direction="rtl">א<tspan fill="red">ב<tspan fill="blue">ג</tspan></tspan>ד</text>
        """), [3, 2, 1, 0])
        XCTAssertEqual(try order("""
        <text x="10" y="50">Aא<tspan fill="red">ב</tspan>גB</text>
        """), [0, 3, 2, 1, 4])
        XCTAssertEqual(try order("""
        <text x="10" y="50">A<tspan direction="rtl" unicode-bidi="bidi-override">B<tspan
        fill="blue">C</tspan>D</tspan>E</text>
        """), [0, 3, 2, 1, 4])
        XCTAssertEqual(try order("""
        <text x="10" y="50">A<tspan direction="rtl" unicode-bidi="bidi-override">B<tspan
        direction="ltr" unicode-bidi="embed">C<tspan fill="green">D</tspan></tspan>E</tspan>F</text>
        """), [0, 4, 2, 3, 1, 5])
        XCTAssertEqual(try order("""
        <text x="100" y="50" direction="rtl">א<tspan>ב</tspan><tspan x="200">ג</tspan>ד</text>
        """), [1, 0, 3, 2])
    }

    func testBidiDirectionOverridesKeepLogicalSources() throws {
        for (attrs, expected) in [
            (#"direction="ltr""#, [0, 1, 3, 2, 4, 5]),
            (#"direction="rtl""#, [4, 5, 3, 2, 0, 1]),
            (#"direction="ltr" unicode-bidi="bidi-override""#, [0, 1, 2, 3, 4, 5]),
            (#"style="direction:rtl; unicode-bidi:bidi-override""#, [5, 4, 3, 2, 1, 0]),
            (#"direction="rtl" unicode-bidi="embed""#, [4, 5, 3, 2, 0, 1])
        ] {
            let drawing = try scene("""
            <text x="180" y="60" font-size="24" \(attrs)>ABאבCD</text>
            """)
            let mapping = try XCTUnwrap(layouts(drawing).first?.geometry.mapping)
            XCTAssertEqual(mapping.coverage.source.text, "ABאבCD")
            XCTAssertEqual(mapping.clusters.map { $0.source.bounds.lowerBound }, expected, attrs)
        }
        let spans = try scene("""
        <g direction="rtl"><text x="200" y="60" unicode-bidi="bidi-override">Z<tspan
          fill="blue">ÁB</tspan><tspan direction="ltr" unicode-bidi="embed">CD</tspan></text></g>
        """)
        XCTAssertEqual(layouts(spans).flatMap { $0.geometry.mapping.clusters.map(\.source.bounds) },
                       [0..<1, 3..<4, 1..<3, 4..<5, 5..<6])
    }

    func testBidiAndCurvedPath() throws {
        let result = try scene("""
        <text x="40" y="50" font-size="20">AאבB</text>
        <defs><path id="arc" d="M20 190Q150 10 290 190"/></defs>
        <text font-size="24"><textPath href="#arc" startOffset="20%">CURVED</textPath></text>
        """)
        let items = layouts(result)
        guard items.count == 2 else { return XCTFail() }
        let mapping = items[0].geometry.mapping
        XCTAssertEqual(mapping.clusters.map { $0.source.bounds.lowerBound }, [0, 2, 1, 3])
        XCTAssertTrue(mapping.runs.allSatisfy { $0.runToUser.tx >= 40 })
        let g = items[1].geometry
        let selection = try g.selection(g.mapping.coverage)
        guard let first = selection.first?.contours.first, let last = selection.last?.contours.first else {
            return XCTFail()
        }
        XCTAssertNotEqual(first[1].y - first[0].y, last[1].y - last[0].y, accuracy: 0.1)
        let center = Point2D(x: (first[0].x + first[2].x) / 2, y: (first[0].y + first[2].y) / 2)
        XCTAssertEqual(result.hitTest(center)?.text?.sources.first?.bounds, 0..<1)
    }

    func testColorGlyphClipAndBudget() throws {
        let xml = """
        <clipPath id="c"><text x="10" y="50" font-size="32">😀</text></clipPath>
        <rect width="90" height="90" clip-path="url(#c)"/>
        """
        let result = try scene(xml)
        XCTAssertFalse(result.definitions.isEmpty)
        XCTAssertNotNil(result.hitTest(.init(x: 26, y: 40)))
        let doc = try SVGDocument(data: Data("<svg>\(xml)</svg>".utf8), source: "", limits: SVGLimits(decodedPixels: 0))
        XCTAssertThrowsError(try doc.scene(text: SVGHarfBuzzProvider())) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("\($0)") }
        }
    }
}

extension TextTests {
    func testScopeValidationAndGraphemeRecovery() throws {
        struct NewRegistryEachTime: SVGTextProvider {
            func layout(_ request: SVGTextRequest) throws -> SVGTextLayout {
                let file = try XCTUnwrap(HBSystemFonts.shared.files.first {
                    $0.deletingPathExtension().lastPathComponent.lowercased() == "helvetica"
                })
                return try SVGHarfBuzzProvider(fontFiles: [file]).layout(request)
            }
        }
        XCTAssertThrowsError(try scene("<text>A<tspan>B</tspan></text>", provider: NewRegistryEachTime())) {
            guard case FontError.wrongScope = $0 else { return XCTFail("\($0)") }
        }
        let parts = layouts(try scene("<text>e<tspan>\u{301}</tspan></text>"))
        XCTAssertEqual(parts.map { $0.geometry.mapping.coverage.bounds }, [0..<2])
    }

    func testClipAndUseKeepDistinctTextHits() throws {
        let result = try scene("""
        <defs>
          <text id="sample" x="10" y="35" font-size="24">Hello</text>
          <clipPath id="left"><rect width="20" height="60"/></clipPath>
        </defs>
        <use href="#sample" clip-path="url(#left)"/>
        <use href="#sample" x="100"/>
        """)
        let a = try XCTUnwrap(result.hitTest(.init(x: 13, y: 28)))
        let b = try XCTUnwrap(result.hitTest(.init(x: 113, y: 28)))
        XCTAssertNotNil(a.text)
        XCTAssertNotNil(b.text)
        XCTAssertNotEqual(a.instance.useChain, b.instance.useChain)
        XCTAssertNil(result.hitTest(.init(x: 28, y: 28)))
        XCTAssertNotNil(result.hitTest(.init(x: 128, y: 28)))
    }
}

extension TextTests {
    func testCollapsedSpaceKeepsOriginalPositionAndStyle() throws {
        let result = try scene("""
        <text x="10" y="45" font-size="20">A   <tspan x="100" font-size="32">B</tspan>  </text>
        """)
        let parts = layouts(result)
        XCTAssertEqual(parts.map { $0.geometry.mapping.coverage.bounds }, [0..<2, 2..<3])
        XCTAssertEqual(parts.first?.geometry.mapping.coverage.source.text, "A B")
        let hit = try XCTUnwrap(result.hitTest(.init(x: 101, y: 40)))
        XCTAssertEqual(hit.text?.sources.first?.bounds, 2..<3)
    }
}

extension TextTests {
    func testInlinePathAndPositionLists() throws {
        let result = try scene("""
        <defs><path id="other" d="M0 200H300"/></defs>
        <text x="20" y="90" dy="3" font-size="20"><textPath path="M10 60H310" href="#other"
            x="45" y="30" startOffset="10%" baseline-shift="10">A<textPath href="#other">ignored</textPath>B</textPath></text>
        """)
        let parts = layouts(result)
        let first = try XCTUnwrap(parts.first)
        XCTAssertEqual(first.geometry.mapping.coverage.source.text, "AB")
        let run = try XCTUnwrap(first.text.runs.first)
        XCTAssertEqual(run.runToUser.tx, 60, accuracy: 0.01)
        XCTAssertEqual(run.runToUser.ty, 53, accuracy: 0.01)
        XCTAssertEqual(parts.last?.text.runs.last?.runToUser.ty, 53)
        XCTAssertNotNil(result.hitTest(.init(x: 63, y: 47))?.text)
        XCTAssertNil(result.hitTest(.init(x: 63, y: 194)))
    }

    func testInlinePathKeepsCompleteSegmentsBeforeSyntaxError() throws {
        let prefix = "M10 60H310"
        for tail in [" INVALID H400", " L100", " Q20 10 30", " A10 10 0 1"] {
            let data = prefix + tail
            let xml = """
            <defs><path id="other" d="M40 150H310"/></defs>
            <text><textPath path="\(data)" href="#other">A</textPath></text>
            """
            let doc = try SVGDocument(data: Data("<svg>\(xml)</svg>".utf8), source: "a.svg", limits: SVGLimits())
            XCTAssertEqual(doc.recovery.truncatedPaths, 1)
            let run = try XCTUnwrap(layouts(scene(xml)).first?.text.runs.first)
            XCTAssertEqual(run.runToUser.tx, 10, accuracy: 0.01)
            XCTAssertEqual(run.runToUser.ty, 60, accuracy: 0.01)
            XCTAssertThrowsError(try SVGDocument.pathData(data))
        }
        let fallback = try scene("""
        <defs><path id="other" d="M40 150H310"/></defs>
        <text><textPath path="M10 60L2" href="#other">A</textPath></text>
        """)
        XCTAssertEqual(layouts(fallback).first?.text.runs.first?.runToUser.ty, 150)
    }

    func testInlinePathFallbackAndBudget() throws {
        let result = try scene("""
        <defs><path id="line" transform="translate(20 0)" d="M10 60H310"/></defs>
        <text><textPath path="q" href="#line">A</textPath></text>
        """)
        let run = try XCTUnwrap(layouts(result).first?.text.runs.first)
        XCTAssertEqual(run.runToUser.tx, 30, accuracy: 0.01)
        XCTAssertThrowsError(try scene("<text><textPath path='q' href='other.svg#p'>X</textPath></text>"))
        let data = Data("<svg><text><textPath path='M0 0L5 5L8 8' href='#a'>A</textPath></text></svg>".utf8)
        let limits = try SVGLimits(inputBytes: 1024, pathElements: 2)
        XCTAssertThrowsError(try SVGDocument(data: data, source: "a.svg", limits: limits)) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testTextAfterPathContinuesAtTheGuideEndpoint() throws {
        let cases = [
            (#"<textPath path="M30 40H130V65">A</textPath>"#, "", Point2D(x: 130, y: 65)),
            (#"<textPath path="M30 40H130V65" startOffset="999">A</textPath>"#, "", Point2D(x: 130, y: 65)),
            (#"<textPath path="M30 40H130V65" side="right">A</textPath>"#, "", Point2D(x: 30, y: 40)),
            (#"<textPath path="M30 40H130V65H30Z" startOffset="-10">A</textPath>"#, "", Point2D(x: 30, y: 50)),
            (#"<textPath path="M30 40H130V65H30Z" startOffset="10%">A</textPath>"#,
             #"writing-mode="tb""#, Point2D(x: 55, y: 40)),
            (##"<textPath href="#guide">A</textPath>"##, "", Point2D(x: 148, y: 74)),
            (#"<textPath path="M30 40H130 M80 95H150">A</textPath>"#, "", Point2D(x: 150, y: 95)),
        ]
        for (guide, mode, anchor) in cases {
            let result = try scene("""
            <defs><path id="guide" transform="translate(18 9)" d="M30 40H130V65"/></defs>
            <text font-size="20" \(mode)>\(guide)水<tspan x="240" y="180">木</tspan></text>
            """, provider: NativeVerticalText())
            let tail = try XCTUnwrap(layouts(result).dropLast().last)
            let caret = try XCTUnwrap(tail.geometry.mapping.carets.first?.position)
            XCTAssertEqual(caret.x, anchor.x, accuracy: 1e-8, guide)
            XCTAssertEqual(caret.y, anchor.y, accuracy: 1e-8, guide)
            let positioned = try XCTUnwrap(layouts(result).last?.geometry.mapping.carets.first?.position)
            XCTAssertEqual(positioned, Point2D(x: 240, y: 180), guide)
        }
        let anchored = try scene("""
        <text><textPath path="M30 40H130">A</textPath><tspan x="220" y="150">B</tspan></text>
        """, provider: NativeVerticalText())
        XCTAssertEqual(layouts(anchored).last?.geometry.mapping.carets.first?.position, Point2D(x: 220, y: 150))
    }
}

extension TextTests {
    func testMissingGuideDoesNotConsumePositions() throws {
        let result = try scene("""
        <text id="label" x="20 80" y="50">A<textPath>ignored</textPath><textPath href="#label">ignored</textPath>B</text>
        """)
        let parts = layouts(result)
        XCTAssertEqual(parts.first?.geometry.mapping.coverage.source.text, "AB")
        let last = try XCTUnwrap(parts.last?.text.runs.last)
        XCTAssertEqual(last.runToUser.tx, 80, accuracy: 0.01)
        XCTAssertTrue(layouts(try scene("<text><textPath>ignored</textPath></text>")).isEmpty)
        XCTAssertThrowsError(try scene("<text><textPath id='p' href='#p'>A</textPath></text>"))
        let forward = try scene("<text><textPath path='M0 0H90' side='unknown'>A</textPath></text>")
        XCTAssertEqual(try XCTUnwrap(layouts(forward).first?.text.runs.first).runToUser.a, 1, accuracy: 0.000001)
        XCTAssertThrowsError(try scene("<text><textPath path='M0 0H90' method='invalid'>A</textPath></text>"))
    }

    func testBasicShapeGuides() throws {
        for shape in [
            "<rect x='10%' y='50' width='100' height='80'/>",
            "<line x1='40' y1='50' x2='140' y2='50'/>",
            "<polyline points='40,50 140,50'/>",
            "<polygon points='40,50 140,50 140,130'/>"
        ] {
            let guide = shape.replacingOccurrences(of: "/>", with: " id='guide' transform='translate(7 8)'/>")
            let result = try scene("""
            <defs>\(guide)</defs><text><textPath href="#guide" startOffset="10">A</textPath></text>
            """)
            let run = try XCTUnwrap(layouts(result).first?.text.runs.first)
            XCTAssertEqual(run.runToUser.tx, 57, accuracy: 0.01, shape)
            XCTAssertEqual(run.runToUser.ty, 58, accuracy: 0.01, shape)
        }
        for guide in ["<circle id='g' cx='100' cy='80' r='60'/>",
                      "<ellipse id='g' cx='100' cy='80' rx='60' ry='40'/>"] {
            let result = try scene("<defs>\(guide)</defs><text><textPath href='#g'>A</textPath></text>")
            let run = try XCTUnwrap(layouts(result).first?.text.runs.first)
            XCTAssertEqual(run.runToUser.tx, 160, accuracy: 2)
            XCTAssertEqual(run.runToUser.ty, 80, accuracy: 1)
            XCTAssertGreaterThan(run.runToUser.b, 0.9)
        }
    }

    func testRightSideReversesContoursAndHitRegions() throws {
        let result = try scene("""
        <text font-size="20"><textPath path="M0 0H100 M100 80H200" side="right" startOffset="10%">A</textPath></text>
        """)
        let run = try XCTUnwrap(layouts(result).first?.text.runs.first)
        XCTAssertEqual(run.runToUser.tx, 180, accuracy: 0.01)
        XCTAssertEqual(run.runToUser.ty, 80, accuracy: 0.01)
        XCTAssertEqual(run.runToUser.a, -1, accuracy: 1e-9)
        XCTAssertNotNil(result.hitTest(.init(x: 175, y: 85))?.text)
        XCTAssertNil(result.hitTest(.init(x: 175, y: 73)))
        for (forward, reverse) in [
            ("M20 20H120V120Z", "M20 20L120 120V20H20"),
            ("M30 40Q60 110 90 50C120 80 140 20 170 50", "M170 50C140 20 120 80 90 50Q60 110 30 40")
        ] {
            func transforms(_ path: String, _ side: String) throws -> [Affine2D] {
                let s = try scene("<text><textPath path='\(path)' side='\(side)'>ABCDEFGH</textPath></text>")
                return layouts(s).flatMap { $0.text.runs.map(\.runToUser) }
            }
            let actual = try transforms(forward, "right")
            XCTAssertFalse(actual.isEmpty)
            XCTAssertEqual(actual, try transforms(reverse, "left"))
        }
    }
}

extension TextTests {
    func testVerticalMixedAnchorAndGraphemeSelection() throws {
        let result = try scene("""
        <g writing-mode="tb"><text x="100" y="120" font-size="24" text-anchor="middle">日本ÁB<tspan fill="red">中</tspan></text></g>
        """)
        let items = layouts(result)
        XCTAssertEqual(items.map { $0.geometry.mapping.coverage.bounds }, [0..<2, 2..<5, 5..<6])
        let runs = items.flatMap { $0.text.runs }
        XCTAssertEqual(runs.first?.orientation, .verticalRightToLeft)
        XCTAssertEqual(try XCTUnwrap(runs.first).runToUser.a, 1, accuracy: 1e-8)
        let sideways = try XCTUnwrap(items.dropFirst().first?.text.runs.first)
        XCTAssertEqual(sideways.runToUser.b, 1, accuracy: 1e-8)
        let start = try XCTUnwrap(items.first?.geometry.mapping.carets.first).position.y
        let end = try XCTUnwrap(items.last?.geometry.mapping.carets.last).position.y
        XCTAssertEqual((start + end) / 2, 120, accuracy: 0.01)
        let hit = try XCTUnwrap(result.hitTest(.init(x: 100, y: start + 12)))
        let source = try XCTUnwrap(hit.text?.sources.first)
        XCTAssertEqual(source.bounds, 0..<1)
        let contour = try XCTUnwrap(result.selection(source, in: hit.instance).first?.contours.first)
        XCTAssertEqual(contour[0].x, contour[1].x, accuracy: 0.001)
        XCTAssertGreaterThan(contour[1].y, contour[0].y)
    }

    func testVerticalPathAndDecorationAxes() throws {
        let result = try scene("""
        <text writing-mode="vertical-lr" font-size="24" x="300" y="10" dy="5" text-decoration="underline"><textPath path="M20 100H220" startOffset="10%">日本</textPath></text>
        """)
        let item = try XCTUnwrap(layouts(result).first)
        let run = try XCTUnwrap(item.text.runs.first)
        XCTAssertEqual(run.orientation, .verticalLeftToRight)
        XCTAssertEqual(run.runToUser.b, -1, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(item.geometry.mapping.carets.first).position.x, 55, accuracy: 0.01)
        XCTAssertEqual(result.hitTest(.init(x: 67, y: 100))?.text?.sources.first?.bounds, 0..<1)
        let lines = result.commands.compactMap { command -> [PathElement2D]? in
            if case .path(let path, _, _) = command { return path }
            return nil
        }
        let line = try XCTUnwrap(lines.first)
        guard case .move(let a) = line.first, case .line(let b) = line.last else { return XCTFail("Missing underline") }
        XCTAssertEqual(a.y, b.y, accuracy: 0.001)
        XCTAssertGreaterThan(b.x, a.x)
    }
}

extension TextTests {
    func testVerticalRTLUsesTheOppositeAnchorEdgeWithoutReversingGlyphs() throws {
        for mode in ["tb", "tb-rl", "vertical-rl", "vertical-lr"] {
            for (anchor, firstY) in [("start", 90.0), ("middle", 105), ("end", 120)] {
                let drawing = try scene("""
                <g direction="rtl"><text x="120" y="120" font-size="20" writing-mode="\(mode)"
                  text-anchor="\(anchor)">水A</text></g>
                """, provider: NativeVerticalText())
                let parts = layouts(drawing)
                XCTAssertEqual(parts.map(\.geometry.mapping.coverage.bounds), [0..<1, 1..<2])
                let origins = try parts.map { try XCTUnwrap($0.geometry.mapping.carets.first?.position.y) }
                XCTAssertEqual(origins.count, 2)
                for (actual, expected) in zip(origins, [firstY, firstY + 20]) {
                    XCTAssertEqual(actual, expected, accuracy: 1e-8)
                }
            }
        }
    }

    func testVerticalRTLDirectionChangesOnlyAnchorNewChunks() throws {
        for mode in ["tb", "tb-rl", "vertical-rl", "vertical-lr"] {
            // A is 10 units and 水 is 20. A direction change alone does not
            // restart the chunk. An explicit y starts a new one.
            let fromTop = try scene("""
            <text x="120" y="120" font-size="20" writing-mode="\(mode)">A<tspan direction="rtl">水</tspan><tspan
              y="190" direction="rtl">水</tspan></text>
            """, provider: NativeVerticalText())
            let fromRTLEnd = try scene("""
            <text x="120" y="120" font-size="20" writing-mode="\(mode)" direction="rtl"
              text-anchor="end">水<tspan direction="ltr">A</tspan><tspan y="190" direction="ltr">A</tspan></text>
            """, provider: NativeVerticalText())
            for (drawing, expected) in [(fromTop, [120.0, 130, 170]), (fromRTLEnd, [120.0, 140, 180])] {
                let parts = layouts(drawing)
                XCTAssertEqual(parts.map(\.geometry.mapping.coverage.bounds), [0..<1, 1..<2, 2..<3], mode)
                XCTAssertEqual(try parts.map { try XCTUnwrap($0.geometry.mapping.carets.first).position.y },
                               expected, mode)
            }
        }
    }

    func testVerticalPathTrackingCrossesStyledSpansAndClosedSeam() throws {
        let drawing = try scene("""
        <g letter-spacing="5"><text writing-mode="tb" font-size="20"><textPath startOffset="-12"
          path="M40 120H140V220H40Z">水<tspan fill="red" letter-spacing="9">木</tspan>日</textPath></text></g>
        """, provider: NativeVerticalText())
        let fragments = layouts(drawing)
        let origins = try fragments.map { try XCTUnwrap($0.geometry.mapping.carets.first?.position) }
        XCTAssertEqual(origins.count, 3)
        // The first cluster spans (40, 132) to (48, 120). The center is
        // (40, 122); the remaining clusters stay on the horizontal edge.
        let chord = hypot(8.0, 12.0)
        let expectedOrigins = [Point2D(x: 40 - 80 / chord, y: 122 + 120 / chord),
                               Point2D(x: 55, y: 120), Point2D(x: 82, y: 120)]
        for (actual, expected) in zip(origins, expectedOrigins) {
            XCTAssertEqual(actual.x, expected.x, accuracy: 1e-8)
            XCTAssertEqual(actual.y, expected.y, accuracy: 1e-8)
        }
    }

    func testClosedPathKeepsBaselineShiftAndRotationInTheLocalFrame() throws {
        let result = try scene("""
        <text rotate="30"><textPath path="M40 120H140V220H40Z" startOffset="-12"
          baseline-shift="6">A<tspan baseline-shift="-2" rotate="-20">B</tspan></textPath></text>
        """, provider: NativeVerticalText())
        let fragments = layouts(result)
        XCTAssertEqual(fragments.count, 2)
        // B spans (40, 122) to (48, 120) across the closing seam.
        // Its center stays on the horizontal segment at (43, 120).
        let chord = hypot(8.0, 2.0)
        let tx = 8.0 / chord, ty = -2.0 / chord
        let expected = [(34.0, 132.0, -60.0),
                        (43 - 5 * tx + 4 * ty, 120 - 5 * ty - 4 * tx, atan2(ty, tx) * 180 / .pi - 20)]
        for (part, (x, y, angle)) in zip(fragments, expected) {
            let origin = try XCTUnwrap(part.geometry.mapping.carets.first?.position)
            let matrix = try XCTUnwrap(part.text.runs.first?.runToUser)
            XCTAssertEqual(origin.x, x, accuracy: 0.001)
            XCTAssertEqual(origin.y, y, accuracy: 0.001)
            XCTAssertEqual(atan2(matrix.b, matrix.a) * 180 / .pi, angle, accuracy: 0.001)
            let point = Point2D(x: x + matrix.a * 2, y: y + matrix.b * 2)
            XCTAssertNotNil(result.hitTest(point)?.text)
        }
    }

    func testOpenPathExtendsEndpointTangentForGlyphOverhang() throws {
        let result = try scene("""
        <text><textPath path="M40 120H46V140" startOffset="-3">A</textPath></text>
        """, provider: NativeVerticalText())
        let part = try XCTUnwrap(layouts(result).first)
        let origin = try XCTUnwrap(part.geometry.mapping.carets.first?.position)
        let matrix = try XCTUnwrap(part.text.runs.first?.runToUser)
        // (37, 120) is reached by extending the first edge; the other end
        // of the cluster is (46, 121), and its center remains at (42, 120).
        let chord = hypot(9.0, 1.0)
        XCTAssertEqual(origin.x, 42 - 45 / chord, accuracy: 1e-8)
        XCTAssertEqual(origin.y, 120 - 5 / chord, accuracy: 1e-8)
        XCTAssertEqual(matrix.a, 9 / chord, accuracy: 1e-8)
        XCTAssertEqual(matrix.b, 1 / chord, accuracy: 1e-8)
    }

    func testClosedPathUsesOneCircuitAcrossCenteredStyleFragments() throws {
        let result = try scene("""
        <text text-anchor="middle"><textPath path="M40 120H60V130H40Z" startOffset="215%"
          side="right">ABC<tspan fill="red">DEFGH</tspan></textPath></text>
        """, provider: NativeVerticalText())
        XCTAssertEqual(layouts(result).flatMap { $0.geometry.mapping.clusters.map(\.source.bounds.lowerBound) },
                       [1, 2, 3, 4, 5, 6])
    }

    func testStretchPatternUsesSharedPlacementAndSeparateGlyphs() throws {
        try checkPatternGlyphs("<textPath path='M26 51H90' method='stretch'>A A</textPath>")
    }

    func testInlinePatternUsesSharedPlacementAndSeparateGlyphs() throws {
        try checkPatternGlyphs("<tspan x='26' y='51' fill-opacity='.5'>A A</tspan>")
    }

    func testSingleFullOpacityPatternKeepsGlyphMask() throws {
        let result = try scene("""
        <defs><pattern id="ink" width="10" height="10" patternUnits="userSpaceOnUse">
          <rect width="10" height="10" fill="orange"/>
        </pattern></defs>
        <text x="10" y="30" fill="url(#ink)">AB</text>
        <text x="10" y="60" fill="none" stroke="url(#ink)" stroke-width="2">AB</text>
        """)
        let masks = result.definitions.values.flatMap { $0 }.filter {
            if case .glyphs = $0 { return true }
            return false
        }
        XCTAssertEqual(masks.count, 2)
    }

    func testTranslucentPatternContentKeepsSeparateGlyphs() throws {
        try checkPatternGlyphs("<tspan x='26' y='51'>A A</tspan>", tileOpacity: 0.5, inkWidth: 0.5)
    }

    func testPartialPatternCellKeepsSeparateGlyphs() throws {
        try checkPatternGlyphs("<tspan x='26' y='51'>A A</tspan>")
    }

    private func checkPatternGlyphs(_ content: String, tileOpacity: Double = 1, inkWidth: Double = 0.25) throws {
        let result = try scene("""
        <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H6V6H0Z M1 1V5H5V1Z"/>
          <glyph unicode=" " horiz-adv-x="1"/></font>
          <pattern id="ink" width=".5" height=".5" patternContentUnits="objectBoundingBox">
            <rect width="\(inkWidth)" height=".5" fill="red" fill-opacity="\(tileOpacity)"/>
          </pattern>
        </defs>
        <text font-family="Boxes" font-size="30" fill="url(#ink)">\(content)</text>
        """)
        var ids = Set<SVGInstance>(), placements = [Affine2D](), starts = [Double]()
        for command in result.commands {
            guard case .pattern(let path, _, let id, _, let placement) = command else { continue }
            ids.insert(id)
            placements.append(placement)
            let box = try PathMeasure(path, tolerance: 0.01).bounds
            starts.append(box.origin.x)
            XCTAssertEqual(box.size.width, 18, accuracy: 1e-8)
            XCTAssertEqual(path.filter { if case .move = $0 { return true }; return false }.count, 2)
        }
        XCTAssertEqual(starts, [26, 38])
        XCTAssertEqual(ids.count, 1)
        XCTAssertEqual(placements.first, placements.last)
        XCTAssertEqual(result.accessibility.first?.label, "A A")
    }

    func testStretchPreservesGlyphContours() throws {
        let body = """
        <defs><font horiz-adv-x="3"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H6V6H0Z M1 1V5H5V1Z"/>
          <glyph unicode=" " horiz-adv-x="1"/></font></defs>
        <text font-family="Boxes" font-size="30" fill="blue" fill-opacity=".5"><textPath
          path="M26 51H90" method="stretch">A A</textPath></text>
        """
        let result = try scene(body)
        let paths = result.commands.compactMap { command -> [PathElement2D]? in
            if case .path(let path, _, _) = command { return path }
            return nil
        }
        XCTAssertEqual(paths.count, 2)
        for (path, x) in zip(paths, [26.0, 38.0]) {
            let bounds = try PathMeasure(path, tolerance: 0.01).bounds
            XCTAssertEqual(bounds.origin.x, x, accuracy: 1e-8)
            XCTAssertEqual(bounds.origin.y, 33, accuracy: 1e-8)
            XCTAssertEqual(bounds.size.width, 18, accuracy: 1e-8)
            XCTAssertEqual(path.filter { if case .move = $0 { return true }; return false }.count, 2)
        }
        XCTAssertEqual(result.accessibility.first?.label, "A A")
    }

    func testStretchRemapsGlyphEndsAcrossGuideTurn() throws {
        // The first box is on the horizontal leg. The second starts six
        // units after the turn, where the upward glyph axis points right.
        let drawing = try scene("""
        <defs><font horiz-adv-x="10"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H6V6H0Z"/></font></defs>
        <text font-family="Boxes" font-size="30"><textPath
          path="M26 51H50V120" method="stretch">AA</textPath></text>
        """)
        let boxes = try drawing.commands.compactMap { command -> Rect2D? in
            guard case .path(let path, _, _) = command else { return nil }
            return try PathMeasure(path, tolerance: 0.01).bounds
        }
        XCTAssertEqual(boxes.count, 2)
        for (box, point) in zip(boxes, [Point2D(x: 26, y: 33), Point2D(x: 50, y: 57)]) {
            XCTAssertEqual(box.origin.x, point.x, accuracy: 1e-8)
            XCTAssertEqual(box.origin.y, point.y, accuracy: 1e-8)
            XCTAssertEqual(box.size.width, 18, accuracy: 1e-8)
            XCTAssertEqual(box.size.height, 18, accuracy: 1e-8)
        }
    }

    func testStretchBendsInkSelectionAndHitCell() throws {
        func letter(_ method: String) throws -> SVGScene {
            try scene("""
            <text font-family="Helvetica" font-size="90" text-anchor="middle"><textPath
                path="M40 220Q180 -20 320 220" method="\(method)" startOffset="50%">H</textPath></text>
            """)
        }
        let rigid = try letter("align")
        let bent = try letter("stretch")
        // At the midpoint the tangent is horizontal. A rigid H ends near
        // x=212. Stretching carries its upper right stem beyond that edge.
        let probe = Point2D(x: 222, y: 55)
        XCTAssertNil(rigid.hitTest(probe))
        let hit = try XCTUnwrap(bent.hitTest(probe))
        let span = try XCTUnwrap(hit.text?.sources.first)
        XCTAssertEqual(span.bounds, 0..<1)
        XCTAssertEqual(span.source.text, "H")
        let contour = try XCTUnwrap(bent.selection(span, in: hit.instance).first?.contours.first)
        XCTAssertGreaterThan(contour.count, 8)
        let rightmost = try XCTUnwrap(contour.max { $0.x < $1.x })
        XCTAssertGreaterThan(rightmost.x, probe.x)
        XCTAssertNotNil(bent.hitTest(rightmost))
        let ink = try XCTUnwrap(bent.commands.compactMap { command -> [PathElement2D]? in
            if case .path(let p, _, _) = command { return p }
            return nil
        }.first)
        let bounds = try PathMeasure(ink, tolerance: 0.01).bounds
        XCTAssertGreaterThan(bounds.size.width, 80)
        XCTAssertEqual(bent.accessibility.first?.label, "H")
        XCTAssertNil(bent.hitTest(.init(x: 240, y: 100)))
    }

    func testStretchReversalDecorationAndQuota() throws {
        let body = """
        <text font-family="Helvetica" font-size="30" text-decoration="underline"><textPath
          path="M20 100H320" side="right" startOffset="20%" method="stretch">A<tspan fill="red">B</tspan></textPath></text>
        """
        let result = try scene(body)
        XCTAssertEqual(result.hitTest(.init(x: 250, y: 110))?.text?.sources.first?.bounds, 0..<1)
        XCTAssertEqual(result.hitTest(.init(x: 230, y: 110))?.text?.sources.first?.bounds, 1..<2)
        let paths = result.commands.compactMap { command -> [PathElement2D]? in
            if case .path(let p, _, _) = command { return p }
            return nil
        }
        XCTAssertEqual(paths.count, 4)
        let limits = try SVGLimits(inputBytes: 2048, pathElements: 16)
        let doc = try SVGDocument(data: Data("<svg>\(body)</svg>".utf8), source: "quota.svg", limits: limits)
        XCTAssertThrowsError(try doc.scene(text: SVGHarfBuzzProvider())) {
            guard case SVGError.limitExceeded = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try scene("<text><textPath path='M0 0H10M80 0H100' method='stretch'>A</textPath></text>"))
    }
}

extension TextTests {
    func testVerticalColumnBaselineAndDisplacedSpan() throws {
        for mode in ["tb", "TB-RL", "vertical-rl", "vertical-lr"] {
            let result = try scene("""
            <g writing-mode="\(mode)"><text font-family="Helvetica" font-size="40" x="180"
             y="30" writing-mode="invalid">H<tspan dx="-50" y="30">H</tspan></text></g>
            """)
            let fragments = layouts(result)
            XCTAssertEqual(fragments.count, 2)
            for (index, part) in fragments.enumerated() {
                let run = try XCTUnwrap(part.text.runs.first)
                let metrics = try part.text.fonts.face(run.font).metrics
                let height = metrics.ascent - metrics.descent
                let origin = try XCTUnwrap(part.geometry.mapping.carets.first).position
                XCTAssertEqual(origin.x, 180 - Double(index) * 50 - height * 20, accuracy: 0.001)
                XCTAssertEqual(origin.y, 30, accuracy: 0.001)
                XCTAssertNotNil(result.hitTest(.init(x: origin.x, y: 40)))
            }
        }
    }

    func testVerticalAliasesUseOneBaselineForRotatedMixedTextAndUnderlines() throws {
        let diagonal = sqrt(0.5)
        for mode in ["tb", "tb-rl", "vertical-rl"] {
            let drawing = try scene("""
            <g style="writing-mode: \(mode)">
              <text x="120" y="30" font-size="20" rotate="0 -45 0" text-decoration="underline">水HA</text>
            </g>
            """, provider: NativeVerticalText(xHeight: 0.4))
            let parts = layouts(drawing)
            let runs = parts.flatMap { $0.text.runs }
            XCTAssertEqual(runs.map(\.orientation), [.verticalRightToLeft, .horizontal, .horizontal], mode)
            guard runs.count == 3 else { continue }
            // The upright advance is 20. The two Latin advances are 10
            // each, on the baseline shifted by (0.8 - 0.2) × 20 / 2.
            let rotated = runs[1].runToUser
            XCTAssertEqual(rotated.a, diagonal, accuracy: 1e-8, mode)
            XCTAssertEqual(rotated.b, diagonal, accuracy: 1e-8, mode)
            for (run, y) in zip(runs.dropFirst(), [50.0, 60.0]) {
                let glyph = try XCTUnwrap(run.glyphs.first)
                let origin = try Geometry64.compose(run.runToUser,
                    .init(a: 1, b: 0, c: 0, d: 1, tx: glyph.position.x, ty: glyph.position.y))
                XCTAssertEqual(origin.tx, 114, accuracy: 1e-8, mode)
                XCTAssertEqual(origin.ty, y, accuracy: 1e-8, mode)
            }

            let lines = drawing.commands.compactMap { command -> (Point2D, Point2D)? in
                guard case .path(let path, let paint, _) = command, paint.stroke != nil,
                      case .move(let start) = path.first, case .line(let end) = path.last else { return nil }
                return (start, end)
            }
            let expected = [
                (Point2D(x: 107.5, y: 30), Point2D(x: 107.5, y: 50)),
                (Point2D(x: 114 - 2.5 * diagonal, y: 50 + 2.5 * diagonal),
                 Point2D(x: 114 + 7.5 * diagonal, y: 50 + 12.5 * diagonal)),
                (Point2D(x: 111.5, y: 60), Point2D(x: 111.5, y: 70)),
            ]
            XCTAssertEqual(lines.count, expected.count, mode)
            for ((start, end), (expectedStart, expectedEnd)) in zip(lines, expected) {
                XCTAssertEqual(start.x, expectedStart.x, accuracy: 1e-8, mode)
                XCTAssertEqual(start.y, expectedStart.y, accuracy: 1e-8, mode)
                XCTAssertEqual(end.x, expectedEnd.x, accuracy: 1e-8, mode)
                XCTAssertEqual(end.y, expectedEnd.y, accuracy: 1e-8, mode)
            }
        }
    }

    func testLegacyRotatedSidewaysSelection() throws {
        let result = try scene("""
        <text x="150" y="80" font-size="36" writing-mode="tb" rotate="-45" text-decoration="underline">H</text>
        """)
        let part = try XCTUnwrap(layouts(result).first)
        let run = try XCTUnwrap(part.text.runs.first)
        XCTAssertEqual(run.runToUser.a, sqrt(0.5), accuracy: 1e-8)
        XCTAssertEqual(run.runToUser.b, sqrt(0.5), accuracy: 1e-8)
        let p = try XCTUnwrap(part.geometry.mapping.carets.first).position
        let hit = try XCTUnwrap(result.hitTest(.init(x: p.x + 5, y: p.y + 5)))
        let source = try XCTUnwrap(hit.text?.sources.first)
        let box = try XCTUnwrap(result.selection(source, in: hit.instance).first?.contours.first)
        XCTAssertEqual(box[1].x - box[0].x, box[1].y - box[0].y, accuracy: 1e-6)
    }

    func testLegacyTextLengthScalesRotatedGlyphsAlongTheColumn() throws {
        for mode in ["tb", "tb-rl"] {
            let result = try scene("""
            <text x="120" y="60" font-size="20" writing-mode="\(mode)" rotate="-45"
              textLength="20" lengthAdjust="spacingAndGlyphs">A</text>
            """, provider: NativeVerticalText())
            let part = try XCTUnwrap(layouts(result).first)
            let mapping = part.geometry.mapping
            let matrix = try XCTUnwrap(part.text.runs.first?.runToUser)
            let origin = try XCTUnwrap(mapping.carets.first?.position)
            XCTAssertEqual(origin.x, 114, accuracy: 1e-8)
            XCTAssertEqual(origin.y, 60, accuracy: 1e-8)
            XCTAssertEqual(matrix.a, sqrt(0.5), accuracy: 1e-8)
            XCTAssertEqual(matrix.b, sqrt(2), accuracy: 1e-8)
            let end = try XCTUnwrap(mapping.carets.last?.position)
            XCTAssertEqual(end.x - origin.x, 10 * sqrt(0.5), accuracy: 1e-8)
            XCTAssertEqual(end.y - origin.y, 10 * sqrt(2), accuracy: 1e-8)
            let contour = try XCTUnwrap(part.geometry.selection(mapping.coverage).first?.contours.first)
            XCTAssertEqual(contour[1].x - contour[0].x, end.x - origin.x, accuracy: 1e-8)
            XCTAssertEqual(contour[1].y - contour[0].y, end.y - origin.y, accuracy: 1e-8)
        }
    }

    func testLegacyTextLengthUnderlineUsesNativeVerticalAdvance() throws {
        for (mode, adjust, length) in [("tb", "spacingAndGlyphs", 80.0), ("tb-rl", "spacing", 60.0)] {
            let result = try scene("""
            <text x="120" y="30" font-size="20" writing-mode="\(mode)" text-decoration="underline"
              textLength="\(length)" lengthAdjust="\(adjust)">水木</text>
            """, provider: NativeVerticalText())
            let lines = result.commands.compactMap { command -> (Point2D, Point2D)? in
                guard case .path(let path, let paint, _) = command, paint.stroke != nil,
                      case .move(let start) = path.first, case .line(let end) = path.last else { return nil }
                return (start, end)
            }
            XCTAssertFalse(lines.isEmpty)
            XCTAssertEqual(try XCTUnwrap(lines.first?.0.y), 30, accuracy: 1e-8)
            XCTAssertEqual(try XCTUnwrap(lines.last?.1.y), 30 + length, accuracy: 1e-8)
        }
    }

    func testVerticalDashContinuesUntilACharacterRotates() throws {
        let drawing = try scene("""
        <text x="120" y="30" font-size="20" writing-mode="tb" rotate="0 0 -45 0"
              style="text-decoration:underline dashed">水木日月山</text>
        """, provider: NativeVerticalText())
        let strokes = drawing.commands.compactMap { command -> (Point2D, Point2D)? in
            guard case .path(let path, let paint, _) = command, paint.stroke != nil,
                  case .move(let start) = path.first, case .line(let end) = path.last else { return nil }
            return (start, end)
        }
        XCTAssertEqual(strokes.count, 3)
        for ((start, end), y) in zip([strokes.first, strokes.last].compactMap { $0 }, [30.0, 90]) {
            XCTAssertEqual(start.x, 107.5, accuracy: 1e-8)
            XCTAssertEqual(end.x, start.x, accuracy: 1e-8)
            XCTAssertEqual(start.y, y, accuracy: 1e-8)
            XCTAssertEqual(end.y, y + 40, accuracy: 1e-8)
        }
        let (start, end) = try XCTUnwrap(strokes.dropFirst().first)
        let expected = 20 * sqrt(0.5)
        XCTAssertEqual(end.x - start.x, expected, accuracy: 1e-8)
        XCTAssertEqual(end.y - start.y, expected, accuracy: 1e-8)
    }

    func testCompressedRotatedUnderlineUsesSignedSpacing() throws {
        let drawing = try scene("""
        <text x="120" y="30" font-size="20" writing-mode="tb-rl" rotate="-45"
              textLength="50" lengthAdjust="spacing" text-decoration="underline">水木日</text>
        """, provider: NativeVerticalText())
        let lengths = drawing.commands.compactMap { command -> Double? in
            guard case .path(let path, let paint, _) = command, paint.stroke != nil,
                  case .move(let start) = path.first, case .line(let end) = path.last else { return nil }
            return hypot(end.x - start.x, end.y - start.y)
        }
        XCTAssertEqual(lengths.count, 3)
        for (length, expected) in zip(lengths, [15.0, 15, 20]) {
            XCTAssertEqual(length, expected, accuracy: 1e-8)
        }
    }
}

extension TextTests {
    func testDeclaredForeignTextAndAlternateGlyphFallback() throws {
        let xml = """
        <!DOCTYPE svg [<!ATTLIST bar id ID #REQUIRED>]>
        <svg xmlns="http://www.w3.org/2000/svg" width="320" height="60">
          <defs><foreignObject><svg><text id="hello">Hello</text><image href="ignored.png"/></svg></foreignObject></defs>
          <foo xmlns="urn:metadata"><bar id="world">Wo<b>rl</b>d</bar><baz id="hidden">bad</baz></foo>
          <text y="30"><tref href="#hello"/> <tref href="#world"/><altGlyph href="#legacy">!</altGlyph><tref href="#hidden"/></text>
          <use href="#world"/>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let result = try doc.scene(text: SVGHarfBuzzProvider())
        XCTAssertTrue(doc.references.isEmpty)
        XCTAssertEqual(result.accessibility.map(\.label).joined(), "Hello World!")
        XCTAssertFalse(layouts(result).isEmpty)
    }
}

extension TextTests {
    func testExternalOutlineFontKerningAndFallback() throws {
        let xml = """
        <svg width="180" height="80">
          <defs><font-face font-family="Demo" unicode-range="U+0-7F"><font-face-src>
            <font-face-uri href="../fonts/face.svg#sample"/>
          </font-face-src></font-face></defs>
          <text x="10" y="30" font-size="20" font-family="Demo,sans-serif">AA </text>
          <text x="10" y="60" font-size="20" font-family="Demo,sans-serif">AB</text>
        </svg>
        """
        let font = """
        <svg><defs><font id="sample" horiz-adv-x="600"><font-face units-per-em="1000" ascent="800" descent="-200"/>
          <glyph unicode="A" glyph-name="a" d="M0 800H500V0H0Z"/><hkern g1="a" g2="a" k="100"/>
        </font></defs></svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "svg/a.svg", limits: SVGLimits())
        let provider = SVGHarfBuzzProvider()
        let result = try doc.scene(resources: ["fonts/face.svg": SVGResource(bytes: Data(font.utf8), revision: "1")],
                                   text: provider)
        let parts = layouts(result)
        let first = try XCTUnwrap(parts.first?.text.runs.first)
        XCTAssertEqual(parts[0].text.runs.flatMap(\.glyphs).map(\.id.value), [65, 65])
        XCTAssertEqual(parts[0].text.runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [10, 20])
        let path = try parts[0].text.fonts.outline(GlyphID(65), in: first.font)
        XCTAssertEqual(path?.first, .move(Point2D(x: 0, y: -0.8)))
        let fallback = try layouts(doc.scene(text: provider))
        XCTAssertEqual(parts.last?.text.runs.first?.font, fallback.last?.text.runs.first?.font)
        XCTAssertNotEqual(first.font, fallback.first?.text.runs.first?.font)

        // The file contains A, but the declaration only admits B.
        let restricted = try SVGDocument(data: Data(xml.replacingOccurrences(of: "U+0-7F", with: "U+0042").utf8),
                                         source: "svg/a.svg", limits: SVGLimits())
        let excluded = try restricted.scene(resources: [
            "fonts/face.svg": SVGResource(bytes: Data(font.utf8), revision: "1")
        ], text: provider)
        XCTAssertEqual(layouts(excluded).first?.text.runs.first?.font, fallback.first?.text.runs.first?.font)
    }
}

extension TextTests {
    func testOutlineFaceSelectionAndAnchoredSpacing() throws {
        let faces = [(400, "normal", 500), (700, "normal", 600), (400, "italic", 700), (700, "italic", 800)]
        var defs = "", resources = [String: SVGResource]()
        for (weight, style, width) in faces {
            let key = "face\(width).svg"
            defs += """
            <font-face font-family="Demo" font-weight="\(weight)" font-style="\(style)">
              <font-face-src><font-face-uri href="\(key)#f"/></font-face-src>
            </font-face>
            """
            let file = """
            <svg><defs><font id="f" horiz-adv-x="\(width)"><font-face units-per-em="1000"/>
            <glyph unicode="A" glyph-name="A" d="M0 0V500H400Z"/><hkern g1="A" g2="A" k="50"/>
            </font></defs></svg>
            """
            resources[key] = SVGResource(bytes: Data(file.utf8), revision: "1")
        }
        let xml = """
        <svg width="300" height="200"><defs>\(defs)</defs>
          <g font-family="Demo" font-size="20" text-anchor="end">
            <text x="100" y="20">AA</text>
            <text x="100" y="40" font-weight="600">AA</text>
            <text x="100" y="60" font-style="italic" font-weight="500">AA</text>
            <text x="100" y="80" font-style="italic" font-weight="bold" letter-spacing="2">AA</text>
            <text x="100" y="100" font-weight="bold" kerning="0">AA</text>
          </g>
        </svg>
        """
        let doc = try SVGDocument(data: Data(xml.utf8), source: "a.svg", limits: SVGLimits())
        let parts = layouts(try doc.scene(resources: resources, text: SVGHarfBuzzProvider()))
        // Two advances minus 1 unit of kerning, plus the explicit gap if present.
        let origins = parts.map { $0.text.runs.map { $0.runToUser.tx + $0.glyphs[0].position.x } }
        XCTAssertEqual(origins, [[81, 90], [77, 88], [73, 86], [67, 84], [76, 88]])
    }

    func testStartAnchorContinuesAcrossRelativeSpans() throws {
        let drawing = try scene("""
        <defs>
          <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/>
          </font>
          <text id="letter">A</text>
        </defs>
        <g font-family="Boxes" font-size="40">
          <text x="8" y="26">A<tspan dx="4" text-anchor="end">A</tspan></text>
          <text x="8" y="58">A<tref href="#letter" dx="8" text-anchor="middle"/></text>
          <text x="8" y="90">A<tspan x="80" text-anchor="end">A</tspan></text>
        </g>
        """)
        let origins: [Double] = layouts(drawing).flatMap(\.text.runs).flatMap { run in
            run.glyphs.map { run.runToUser.tx + $0.position.x }
        }
        // Relative offsets continue after the first 20-unit advance.
        // Only the last span starts a new chunk, ending at 80.
        XCTAssertEqual(origins, [8, 32, 8, 36, 8, 60])
    }

    func testAnchoredKerningFromContainersAndUse() throws {
        let drawing = try scene("""
        <defs>
          <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/>
          </font>
          <text id="pair" x="80" text-anchor="end" font-family="Boxes" font-size="40" kerning="inherit">AA</text>
        </defs>
        <g font-size="20" kerning=".2em">
          <text x="48" y="26" text-anchor="middle" font-family="Boxes" font-size="40">AA</text>
          <text x="8" y="90" font-family="Boxes" font-size="40" kerning=".2em">AA</text>
        </g>
        <use href="#pair" y="58" font-size="30" kerning=".2em"/>
        """)
        let origins: [Double] = layouts(drawing).flatMap(\.text.runs).flatMap { run in
            run.glyphs.map { run.runToUser.tx + $0.position.x }
        }
        // Advances 20 each, gaps 4, 8 (local declaration), 6 (instance).
        XCTAssertEqual(origins, [26, 50, 8, 36, 34, 60])
    }

    func testSpacingFromContainersAndUseInstances() throws {
        let drawing = try scene("""
        <defs><font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
          <glyph unicode="A" d="M0 0V500H300V0Z"/><glyph unicode=" " horiz-adv-x="250"/>
        </font>
        <text id="label" x="8" font-family="Boxes" font-size="40" letter-spacing="inherit">A A</text></defs>
        <g font-size="20" letter-spacing=".2em">
          <g font-size="10" word-spacing="-.3em">
            <text x="8" y="26" font-family="Boxes" font-size="40"><tspan>A A</tspan></text>
          </g>
        </g>
        <use href="#label" y="58" font-size="20" letter-spacing=".2em" word-spacing=".3em"/>
        <use href="#label" y="90" font-size="30" letter-spacing=".2em" word-spacing=".3em"/>
        """)
        let positions: [Double] = layouts(drawing).flatMap { layout -> [Double] in
            layout.text.runs.flatMap { run -> [Double] in
                run.glyphs.filter { $0.id.value == 65 }.map { run.runToUser.tx + $0.position.x }
            }
        }
        // Base x = 8 + 20 + 10. Each row adds two letter gaps and one word gap.
        XCTAssertEqual(positions, [8, 43, 8, 52, 8, 59])
    }

    func testInheritedSpacingUsesDeclaringFontSize() throws {
        let drawing = try scene("""
        <defs><font horiz-adv-x="500"><font-face font-family="Inline" units-per-em="1000"/>
          <glyph unicode="A" d="M0 0V500H300V0Z"/><glyph unicode=" " horiz-adv-x="250"/>
        </font></defs>
        <text font-family="Inline" font-size="20" letter-spacing=".2em" word-spacing=".3em">
          <tspan x="8" y="30" font-size="40">A A</tspan>
          <tspan font-size="10"><tspan x="8" y="60" font-size="40"
            letter-spacing="inherit" word-spacing="inherit">A A</tspan></tspan>
          <tspan x="8" y="90" font-size="40" letter-spacing=".2em" word-spacing=".3em">A A</tspan>
          <tspan x="8" y="120" font-size="40" letter-spacing="normal" word-spacing="normal">A A</tspan>
        </text>
        """)
        let runs = layouts(drawing).flatMap(\.text.runs)
        for (baseline, last) in [(30, 52), (60, 52), (90, 66), (120, 38)] {
            let x: [Double] = runs.flatMap { run -> [Double] in
                run.glyphs.filter { $0.id.value == 65 && run.runToUser.ty + $0.position.y == Double(baseline) }
                    .map { run.runToUser.tx + $0.position.x }
            }
            // Two tracking gaps plus one separator, on top of 20 + 10 advance.
            XCTAssertEqual(x, [8, Double(last)], "baseline \(baseline)")
        }
    }

    func testInlineOutlineGlyphCoordinatesAndWordSpacing() throws {
        let parts = try layouts(scene("""
        <defs><font horiz-adv-x="500"><font-face font-family="Inline" units-per-em="1000"/>
          <glyph unicode="A" d="M0 0V500H400Z"/><glyph unicode=" " horiz-adv-x="250"/>
        </font></defs>
        <g font-family="Inline" font-size="20">
          <text x="20 40 60" y="35">AAA</text>
          <text x="20" y="65" word-spacing="3">A A</text>
        </g>
        """))
        let origins = parts.map { $0.text.runs.map { $0.runToUser.tx + $0.glyphs[0].position.x } }
        XCTAssertEqual(origins, [[20], [40], [60], [20, 31.5, 38]])
        XCTAssertEqual(parts.flatMap { $0.text.runs.flatMap(\.glyphs).map(\.id.value) }, [65, 65, 65, 65, 32, 65])
    }
}

extension TextTests {
    func testInheritedVerticalGlyphOrientationAndBaselineShift() throws {
        let drawing = try scene("""
        <g writing-mode="tb" glyph-orientation-vertical="0" font-size="20">
          <text x="60" y="10">A<tspan baseline-shift="7">B</tspan>C</text>
          <text x="90" y="10" style="glyph-orientation-vertical:auto">A水</text>
          <text x="120" y="10" style="glyph-orientation-vertical:90deg">水</text>
          <text x="150" y="10" glyph-orientation-vertical="bad">A</text>
          <text x="180" y="10" writing-mode="lr">A</text>
        </g>
        """, provider: NativeVerticalText())
        let runs = layouts(drawing).flatMap { $0.text.runs }
        XCTAssertEqual(runs.map(\.orientation), [.verticalRightToLeft, .verticalRightToLeft, .verticalRightToLeft,
            .horizontal, .verticalRightToLeft, .horizontal, .verticalRightToLeft, .horizontal])
        guard runs.count == 8 else { return }
        // Upright cells advance by 20, with only B moving right of the column.
        for (run, point) in zip(runs, [Point2D(x: 60, y: 10), Point2D(x: 67, y: 30), Point2D(x: 60, y: 50)]) {
            XCTAssertEqual(run.runToUser.a, 1, accuracy: 1e-9)
            XCTAssertEqual(run.runToUser.b, 0, accuracy: 1e-9)
            XCTAssertEqual(run.runToUser.tx, point.x, accuracy: 1e-9)
            XCTAssertEqual(run.runToUser.ty, point.y, accuracy: 1e-9)
        }
    }
}

extension TextTests {
    func testAlternateGlyphAndLigatureKeepSourceAndAdvance() throws {
        let parts = try layouts(scene("""
        <defs><font horiz-adv-x="5"><font-face font-family="Boxes" units-per-em="10"/>
          <glyph unicode="A" d="M0 0H3V5H0Z"/>
          <glyph unicode="AA" horiz-adv-x="8" d="M0 0H7V3H0Z"/>
          <glyph id="tall" horiz-adv-x="6" d="M0 0H4V8H0Z"/>
        </font><altGlyphDef id="alt"><glyphRef href="#tall"/></altGlyphDef></defs>
        <text font-family="Boxes" font-size="20" x="60" y="24" text-anchor="end"><altGlyph href="#alt">X</altGlyph>
        <altGlyph href="#missing">A</altGlyph>AA</text>
        """))
        let runs = parts.flatMap { $0.text.runs }
        XCTAssertEqual(parts.first?.geometry.mapping.coverage.source.text, "XAAA")
        XCTAssertEqual(parts.flatMap { $0.geometry.mapping.clusters.map(\.source.bounds) }, [0..<1, 1..<2, 2..<4])
        XCTAssertEqual(runs.map { $0.runToUser.tx + $0.glyphs[0].position.x }, [22, 34, 44])
        XCTAssertEqual(runs.flatMap(\.glyphs).map(\.advance.x), [12, 10, 16])
    }
}

extension TextTests {
    func testTextPathUsesCSSGuideGeometry() throws {
        let drawing = try scene("""
        <defs>
          <font horiz-adv-x="500"><font-face font-family="Boxes" units-per-em="1000"/>
            <glyph unicode="A" d="M0 0V500H300V0Z"/>
          </font>
          <path id="rail" d="M0 26H40" style="d:path('M12 26H92')"/>
        </defs>
        <text font-family="Boxes" font-size="20"><textPath href="#rail" startOffset="25%">A</textPath></text>
        """)
        let origins: [Double] = layouts(drawing).flatMap(\.text.runs).flatMap { run in
            run.glyphs.map { run.runToUser.tx + $0.position.x }
        }
        XCTAssertEqual(origins, [32])
    }
}

extension TextTests {
    func testFirstLetterPaintOnNestedGrapheme() throws {
        let result = try scene("""
        <style>text::first-letter { fill: red } #a::first-letter { fill: var(--ink) }</style>
        <text id="a" y="40" style="--ink:lime;fill:blue"><tspan>A&#x301;B</tspan></text>
        """)
        var colors: [SIMD4<Double>] = []
        for command in result.commands {
            if case .glyphs(_, let paint) = command, case .color(let color) = paint.fill {
                colors.append(color.channels)
            }
        }
        XCTAssertEqual(colors, [.init(0, 1, 0, 1), .init(0, 0, 1, 1)])
        XCTAssertEqual(result.accessibility.map(\.label), ["A\u{301}B"])
    }

    func testUnknownInlineSubtreeDoesNotConsumePositions() throws {
        let result = try scene("""
        <text x="10 50" y="30">A<unknown><tspan>XX</tspan></unknown><altGlyph>YY</altGlyph>B</text>
        """)
        XCTAssertEqual(result.accessibility.map(\.label), ["AB"])
        let runs = layouts(result).flatMap(\.text.runs)
        XCTAssertEqual(runs.flatMap { run in run.glyphs.map { run.runToUser.tx + $0.position.x } }, [10, 50])
    }

    func testInvalidTextPathSideKeepsForwardDirection() throws {
        for side in ["", "invalid", "left", "right"] {
            let result = try scene("""
            <path id="p" d="M10 80H290"/>
            <text><textPath href="#p" side="\(side)">A</textPath></text>
            """)
            let run = try XCTUnwrap(layouts(result).first?.text.runs.first)
            XCTAssertEqual(run.runToUser.a, side == "right" ? -1 : 1, accuracy: 0.000001)
        }
    }
}

extension TextTests {
    func testExplicitAndWrappedLineAnchors() throws {
        func origins(_ body: String) throws -> [Point2D] {
            try layouts(scene("<g font-size='20' style='line-height:1.5' text-anchor='middle'>\(body)</g>"))
                .flatMap { $0.text.runs }.flatMap { run in
                    run.glyphs.map { Point2D(x: run.runToUser.tx + $0.position.x,
                                             y: run.runToUser.ty + $0.position.y) }
                }
        }
        let two = try origins("<text x='100' y='40'>AA</text><text x='100' y='70'>AA</text>")
        XCTAssertEqual(two.count, 4)
        XCTAssertEqual(try origins("<text x='100' y='40' style='white-space:pre-line'>AA\n  AA</text>"), two)
        XCTAssertEqual(try origins("<text x='100' y='40' style='inline-size:2em'>AA AA</text>"), two)
        XCTAssertEqual(try origins("<text><tspan x='100' y='40'>AA</tspan>\n  <tspan x='100' y='70'>AA</tspan></text>"), two)
        let blank = try origins("<text x='100' y='40' style='white-space:pre-line'>AA\n\nAA</text>")
        XCTAssertEqual(blank, try origins("<text x='100' y='40'>AA</text><text x='100' y='100'>AA</text>"))
        XCTAssertEqual(try origins("<text x='100' y='40' style='inline-size:1px'>AAAA</text>"),
                       try origins("<text x='100' y='40'>AAAA</text>"))
    }
}
