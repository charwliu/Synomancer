// External consumer of the documented interfaces. Type-check only.
import GraphicsCore
import GraphicsCoreCG
import GraphicsCoreCT
import CSS
import SVG

func textSample(_ style: CSSComputedStyle, parent: FontRequest, context: CSSLengthContext,
                transform: Affine2D,
                makeGeometry: (TextMapping) throws -> any TextGeometry) throws {
    let map = TextIndexMap("甲🙂e\u{301}乙")
    let span = try map.range(0..<map.text.utf8.count, in: .utf8)
    let font = try style.font(parent: parent, context: context)
    let registry = CoreTextFonts.makeRegistry()
    _ = try registry.match(span, request: font.request)
    let blob = try registry.makeExtractor().shape(span, request: font.request)
    guard let mapping = blob.mapping else { throw TextIndexError.unavailable }
    let geometry = try makeGeometry(mapping)
    _ = try mapping.clusters(overlapping: map.convert(span, to: .unicodeScalar))
    let resources: any FontResources = blob.fonts
    _ = try TextBlob(mapping: mapping, fonts: resources)
    _ = try geometry.selection(span)
    _ = try GraphicsCG.transform(transform)
}

func resolveSample<T: CSSElementTree>(_ tree: T, id: T.ID, sheets: [CSSSheet],
                                      size: Size2D, lengths: CSSLengthContext,
                                      box: Rect2D, color: ColorValue) throws {
    let interaction: CSSInteraction = tree.interaction(id)
    let flags: UInt8 = interaction.intersection([.visited, .hover, .active]).rawValue
    _ = CSSInteraction(rawValue: flags)
    let cascade = try CSSCascade(sheets: sheets, profile: .xhtml, viewport: size)
    let style = try cascade.style(for: id, in: tree)
    _ = try style.border().radii(in: box, context: lengths)
    for layer in try style.background().layers {
        if case .gradient(let g) = layer.image {
            _ = try g.brush(in: box, context: lengths, current: color)
        }
    }
}

func projectSample(_ projection: TextProjection, input: GraphicsCore.TextRange,
                   point: Point2D, scene: SVGScene) throws {
    for range in try projection.forward(input, affinity: .downstream) {
        _ = try projection.reverse(range, affinity: .upstream)
    }
    if let hit = scene.hitTest(point), let source = hit.text?.sources.first {
        _ = try scene.selection(source, in: hit.instance)
    }
}

import SwiftMath
import MathSystemRenderer
import SwiftMarkdown
import MarkdownRenderer
import MarkdownSystemRenderer

func formulaSample(_ source: GraphicsCore.TextRange, syntax: MathSyntax, font: FontRequest,
                   color: ColorValue, placement: Affine2D) throws -> MarkdownItem {
    let expression = try MathExpression.parse(source, syntax: syntax, maxBytes: 4096,
                                              maxNodes: 256, maxDepth: 24)
    let box = try MathLayout.typeset(expression, display: false, width: 360, font: font,
                                     color: color, fonts: MathFonts.system(CoreTextFonts.makeRegistry()), maxBytes: 1 << 22)
    _ = try MathSystem.render(box, scale: 2, maxBytes: 1 << 24)
    return .formula(box, placement)
}

func markdownSample(font: FontRequest, color: ColorValue, region: Rect2D) async throws {
    let doc = try MarkdownDocument.parse("🙂 $x$", profile: .note, maxBytes: 4096, maxNodes: 256, maxDepth: 24)
    let original = try doc.source.range(0..<4, in: .utf8)
    let result = try doc.applying([MarkdownEdit(range: original, replacement: "甲")])
    _ = try result.selection(original, affinity: .downstream)
    let edited = result.document
    let page = try await MarkdownLayout.layout(edited, width: 360, font: font, color: color,
        fonts: MathFonts.system(CoreTextFonts.makeRegistry()), resources: nil, maxBytes: 1 << 24)
    let backend: any MarkdownBackend = MarkdownSystem()
    _ = try await backend.render(page, region: region, scale: 2, maxBytes: 1 << 24)
}

import MathMVGRenderer
import MarkdownMVGRenderer

func markdownVector(_ renderer: MVGRenderer, box: MathBox) throws -> any MarkdownBackend {
    _ = try MathRecorder.record(box)
    return MarkdownVector(renderer: renderer)
}

import Metal
import MVG
import SVGRenderer

func gradientSample(_ geometry: GraphicsCore.Gradient.Geometry, stops: [ColorStop],
                    transform: Affine2D) throws -> (GraphicsCore.Paint, MVG.Paint) {
    let gradient = GraphicsCore.Gradient(geometry: geometry, stops: stops, interpolation: .displayP3,
                                         spread: .reflect, toUser: transform)
    let ramp = MVG.Gradient([.init(0, .black), .init(1, .white)], extend: .reflect)
    return (try GraphicsCore.Paint(fill: .gradient(gradient)), .linear(ramp, from: .zero, to: .init(1, 0)))
}

func vectorSample(_ device: any MTLDevice, scene: SVGScene,
                  request: RenderRequest, budget: MVGBudget) async throws {
    let output: GraphicsCore.ColorSpace = request.output
    _ = try RenderRequest(pageToPixels: request.pageToPixels, region: request.region, output: output)
    let list = try SVGRecorder.record(scene)
    let renderer = try MVGRenderer(device: device, budget: budget)
    let compiled = try await renderer.compile(list)
    _ = try compiled.intersecting(scene.bounds)
    let prepared = try await renderer.prepare(compiled, request: request)
    let ticket = try await renderer.submit(prepared)
    _ = try await ticket.result()
    await renderer.trim()
}
