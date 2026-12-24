import CSS
import GraphicsCore
import XCTest

private struct Elements: CSSElementTree {
    func name(_ id: Int) -> (namespace: String?, local: String) { (nil, id == 0 ? "body" : "p") }
    func attribute(_ local: String, namespace: String?, of id: Int) -> String? { nil }
    func parent(_ id: Int) -> Int? { id == 0 ? nil : 0 }
    func children(_ id: Int) -> [Int] { id == 0 ? [1] : [] }
    func presentation(_ id: Int) -> [String: String] { [:] }
}

@MainActor
final class StyleTests: XCTestCase {
    private let box = Rect2D(origin: .init(x: 10, y: 20), size: .init(width: 200, height: 100))
    private func style(_ declarations: String, parent: CSSComputedStyle? = nil) throws -> CSSComputedStyle {
        let sheet = try CSSSheet("p { \(declarations) }", source: "chapters/styles/a.css")
        return try CSSCascade(sheets: [sheet], profile: .xhtml, viewport: box.size)
            .style(for: 1, in: Elements(), inheriting: parent)
    }
    private var context: CSSLengthContext {
        get throws { try CSSLengthContext(basis: nil, em: 16, rem: 16, ex: 8, ch: 9, viewport: box.size) }
    }
    private var ink: ColorValue { get throws { try ColorValue(.init(0, 1, 0, 1), in: .sRGB) } }

    func testLayerOrderURLAndTile() throws {
        let result = try style(#"""
            background: url('A\,b.png') right 5px bottom 10% / 50% auto no-repeat content-box padding-box,
                linear-gradient(red, transparent) center / cover repeat-x #123;
            """#).background()
        XCTAssertEqual(result.layers.count, 2)
        guard let front = result.layers.first, case let .url(reference, base) = front.image,
              case .value(let color) = result.color else { return XCTFail() }
        XCTAssertEqual(reference, "A,b.png")
        XCTAssertEqual(base, "chapters/styles/a.css")
        XCTAssertEqual(color.channels.x, 1.0 / 15, accuracy: 0.0001)
        XCTAssertEqual(front.origin, .content)
        XCTAssertEqual(front.clip, .padding)
        XCTAssertEqual(front.horizontal, .none)
        let tile = try front.tile(in: box, intrinsic: .init(width: 40, height: 20), context: context)
        XCTAssertEqual(tile, .init(origin: .init(x: 105, y: 65), size: .init(width: 100, height: 50)))
        let back = try XCTUnwrap(result.layers.last)
        XCTAssertEqual(back.horizontal, .tile)
        XCTAssertEqual(back.vertical, .none)
        XCTAssertEqual(try back.tile(in: box, intrinsic: nil, context: context), box)
    }

    func testRoundAndCycledLists() throws {
        let layers = try style("""
            background-image: none, url(test), url(other);
            background-size: 59px auto; background-repeat: space, round no-repeat;
            background-position: center
            """).background().layers
        XCTAssertEqual(layers.count, 2)
        let front = try XCTUnwrap(layers.first)
        let tile = try front.tile(in: box, intrinsic: .init(width: 10, height: 5), context: context)
        XCTAssertEqual(tile.size.width, 200.0 / 3, accuracy: 1e-8)
        XCTAssertEqual(tile.size.height, 100.0 / 3, accuracy: 1e-8)
        XCTAssertEqual(try layers.last?.tile(in: box, intrinsic: nil, context: context).origin.x, 10)
    }

    private func brush(_ image: String) throws -> Brush {
        let layer = try XCTUnwrap(style("background-image: \(image)").background().layers.first)
        guard case .gradient(let gradient) = layer.image else { throw CSSError.unsupported(image) }
        return try gradient.brush(in: box, context: context, current: ink)
    }

    func testStopsAndRepeatGeometry() throws {
        let brush = try brush("repeating-linear-gradient(to right in srgb-linear, currentColor 20px, blue, transparent 60px 80px)")
        guard case .gradient(let g) = brush, case let .linear(a, b) = g.geometry else { return XCTFail() }
        XCTAssertEqual(g.interpolation, .linearSRGB)
        XCTAssertEqual(g.spread, .repeatPattern)
        let stops = g.stops
        XCTAssertEqual(a, .init(x: 30, y: 70))
        XCTAssertEqual(b, .init(x: 90, y: 70))
        XCTAssertEqual(stops.count, 4)
        XCTAssertEqual(stops.first?.color, try ink)
        XCTAssertEqual(stops.last?.color.channels.w, 0)
        XCTAssertEqual(stops[1].offset, 1.0 / 3, accuracy: 1e-8)
    }

    func testEllipseAndSweep() throws {
        let ellipse = try brush("radial-gradient(ellipse 50% 25% at 25% 50%, red, blue)")
        guard case .gradient(let g) = ellipse, case let .radial(center, radius, _, _) = g.geometry else { return XCTFail() }
        XCTAssertEqual(center, .init(x: 60, y: 70))
        XCTAssertEqual(radius, 100)
        XCTAssertEqual(g.toUser.d, 0.25)
        let sweep = try brush("conic-gradient(from 90deg at right top, red 0turn, blue 180deg, red)")
        guard case .gradient(let cone) = sweep, case let .sweep(point, a, b) = cone.geometry else { return XCTFail() }
        let stops = cone.stops
        XCTAssertEqual(point, .init(x: 210, y: 20))
        XCTAssertEqual(a, 0, accuracy: 1e-8)
        XCTAssertEqual(b, 2 * .pi, accuracy: 1e-8)
        XCTAssertEqual(stops.map(\.offset), [0, 0.5, 1])
    }

    func testPhysicalEdgesAndOverlap() throws {
        let result = try style("""
            --edge: thick double currentColor; border-left-width: 2em !important;
            border: var(--edge); border-top: 1px dashed red; border-radius: 80% 40% / 60%;
            """).border()
        XCTAssertEqual(try result.left.width.resolve(in: context), 32)
        XCTAssertEqual(try result.bottom.width.resolve(in: context), 5)
        XCTAssertEqual(result.right.style, .double)
        XCTAssertEqual(result.top.style, .dashed)
        let radii = try result.radii(in: box, context: context)
        XCTAssertEqual(radii.topLeft.width, 400 / 3.0, accuracy: 1e-8)
        XCTAssertEqual(radii.bottomRight.height, 50, accuracy: 1e-8)
    }

    func testDecorationPropagation() throws {
        let root = try style("text-decoration: underline overline 0.1em wavy blue; text-underline-offset: -1px")
        let child = try style("text-decoration: line-through dotted", parent: root)
        let layers = try child.decorations()
        XCTAssertEqual(layers.count, 2)
        XCTAssertEqual(layers.first?.lines, [.underline, .overline])
        XCTAssertEqual(layers.first?.style, .wavy)
        XCTAssertEqual(try layers.first?.offset?.resolve(in: context), -1)
        XCTAssertEqual(try layers.first?.thickness?.resolve(in: context), 1.6)
        XCTAssertEqual(layers.last?.style, .dotted)
        XCTAssertEqual(try style("text-decoration:none", parent: root).decorations().count, 1)
        XCTAssertTrue(try style("display:inline-block", parent: root).decorations().isEmpty)
    }

    func testFontRequestAndRelativeInheritance() throws {
        let base = try FontRequest(descriptor: FontDescriptor(families: ["Foo"]), size: 20, style: .normal,
            language: "zh", script: "Hani", features: FontFeatures([:]), orientation: .horizontal)
        let root = try style("""
            font: italic 600 150%/1.5 'A, B', serif; font-feature-settings: 'ss01' 2;
            font-variation-settings: 'wght' 620; writing-mode: vertical-rl
            """)
        let font = try root.font(parent: base, context: context)
        for mode in ["tb", "tb-rl", "vertical-rl"] {
            let resolved = try style("writing-mode: \(mode)").font(parent: base, context: context)
            XCTAssertEqual(resolved.request.orientation, .verticalRightToLeft)
        }
        for mode in ["lr", "lr-tb", "rl", "rl-tb"] {
            let resolved = try style("writing-mode: \(mode)").font(parent: font.request, context: context)
            XCTAssertEqual(resolved.request.orientation, .horizontal)
        }
        XCTAssertEqual(font.request.size, 30)
        XCTAssertEqual(font.lineHeight, 45)
        XCTAssertEqual(font.request.descriptor.families, ["A, B", "serif"])
        let inherited = try style("color:red", parent: root).font(parent: font.request, context: context)
        XCTAssertEqual(inherited.request.size, 30)
        let child = try style("font-size:calc(1em + 1ch)", parent: root).font(parent: font.request, context: context)
        XCTAssertEqual(child.request.size, 39)
        XCTAssertEqual(child.lineHeight, 58.5)
        XCTAssertEqual(child.request.descriptor.variations["wght"], 620)
        XCTAssertEqual(child.request.features.values["ss01"], 2)
        XCTAssertEqual(child.request.descriptor.weight, 600)
        XCTAssertEqual(child.request.orientation, .verticalRightToLeft)
        guard case .italic = child.request.style else { return XCTFail() }
    }

    func testInvalidFontShorthandAndLigatureReset() throws {
        let base = try FontRequest(descriptor: FontDescriptor(families: ["Foo"]), size: 20, style: .normal,
            language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
        let root = try style("""
            font: bold 18px/1.5 serif; font: 24px/bad sans-serif; font: italic italic 32px serif;
            font-variant-ligatures: none; font-feature-settings: 'ss01' 1
            """)
        let parent = try root.font(parent: base, context: context)
        XCTAssertEqual(parent.request.size, 18)
        XCTAssertEqual(parent.lineHeight, 27)
        XCTAssertEqual(parent.request.features.values["liga"], 0)
        let child = try style("font-variant-ligatures: normal", parent: root)
            .font(parent: parent.request, context: context)
        XCTAssertNil(child.request.features.values["liga"])
        XCTAssertEqual(child.request.features.values["ss01"], 1)
    }

    func testShorthandResetAndRecovery() throws {
        let result = try style("""
            border: 2px solid blue; border: nonsense; border-right: initial;
            --layer: url(x.png) left top / contain; background: var(--layer);
            background-position: right bottom; text-decoration: underline; color: red
            """)
        XCTAssertEqual(try result.border().left.style, .solid)
        XCTAssertEqual(try result.border().right.style, .none)
        let front = try XCTUnwrap(result.background().layers.first)
        let tile = try front.tile(in: box, intrinsic: .init(width: 20, height: 20), context: context)
        XCTAssertEqual(tile.origin, .init(x: 110, y: 20))
        let child = try style("color: blue", parent: result)
        guard case .value(let color) = try child.decorations().first?.color else { return XCTFail() }
        XCTAssertEqual(color.channels, .init(1, 0, 0, 1))
    }

    func testLimitsAndDegenerateGradient() throws {
        let list = Array(repeating: "url(x)", count: 33).joined(separator: ",")
        XCTAssertThrowsError(try style("background-image: \(list)").background()) { error in
            guard case CSSError.limitExceeded = error else { return XCTFail() }
        }
        guard case .color(let last) = try brush("repeating-linear-gradient(blue 30%, currentColor 20%)")
        else { return XCTFail() }
        XCTAssertEqual(last, try ink)
        XCTAssertThrowsError(try style("background:image-set(url(a) 2x)").background())
    }

    func testUnsupportedValues() throws {
        XCTAssertThrowsError(try brush("linear-gradient(in oklab, red, blue)"))
        XCTAssertThrowsError(try brush("linear-gradient(red, 20%, blue)"))
        XCTAssertThrowsError(try style("background-image: image-set(url(a) 2x)").background())
        XCTAssertThrowsError(try style("border-left-width: 20%").border())
        XCTAssertThrowsError(try style("text-decoration-line: spelling-error").decorations())
    }
}

extension StyleTests {
    func testSVGWritingModeFallback() throws {
        func mode(_ declarations: String) throws -> String? {
            let sheet = try CSSSheet("body { writing-mode: tb } p { \(declarations) }", source: "a.svg")
            let cascade = try CSSCascade(sheets: [sheet], profile: .svg, viewport: box.size)
            let parent = try cascade.style(for: 0, in: Elements())
            return try cascade.style(for: 1, in: Elements(), inheriting: parent)["writing-mode"]?.tokens
        }
        XCTAssertEqual(try mode("writing-mode: lr; writing-mode: random !important"), "lr")
        XCTAssertEqual(try mode("writing-mode: lr; --bad: random; writing-mode: var(--bad)"), "tb")
        XCTAssertEqual(try mode("writing-mode: var(--mode, vertical-lr)"), "vertical-lr")
        XCTAssertEqual(try mode("writing-mode: sideways-rl"), "sideways-rl")
        XCTAssertEqual(try style("writing-mode: random")["writing-mode"]?.tokens, "random")
    }
}
