// External consumer of the documented interfaces. Type-check only.
import SwiftGraphicsCore
import SwiftGraphicsCoreCG
import SwiftGraphicsCoreCT
import SwiftCSS
import SwiftSVG
import SVGSystemRenderer
import SwiftEBook
import EBookRenderer
import EBookSystemRenderer

func textSample(_ style: CSSComputedStyle, parent: FontRequest, context: CSSLengthContext,
                paint: Paint, transform: Affine2D,
                makeGeometry: (TextMapping) throws -> any TextGeometry) throws -> EBookTextFragment {
    let map = TextIndexMap("甲🙂e\u{301}乙")
    let span = try map.range(0..<map.text.utf8.count, in: .utf8)
    let font = try style.font(parent: parent, context: context)
    let registry = CoreTextFonts.makeRegistry()
    _ = try registry.match(span, request: font.request)
    let snapshot = try registry.makeExtractor().shape(span, request: font.request)
    guard let mapping = snapshot.mapping else { throw TextIndexError.unavailable }
    let geometry = try makeGeometry(mapping)
    _ = try mapping.clusters(overlapping: map.convert(span, to: .unicodeScalar))
    _ = try TextSnapshot(mapping: mapping, fonts: snapshot.fonts)
    _ = try geometry.selection(span)
    _ = try GraphicsCG.transform(transform)
    return try EBookTextFragment(text: snapshot, paint: paint, geometry: geometry, toPage: transform)
}

func systemSample(_ source: any BookSource, layout: ReadingLayout) async throws -> ImageResource {
    let book = try await BookSession.open(source, maxResidentBytes: 1 << 26)
    let spread = try await book.display(at: nil, layout: layout, highlights: [], overlayRevision: 0)
    if let next = spread.next {
        let location = try await book.resolve(next)
        _ = try await book.locate(location)
    }
    let image = try await SystemBackend(scale: 2, maxBytes: 1 << 26).render(spread)
    await book.close()
    return image
}

func resolveSample<T: CSSElementTree>(_ tree: T, id: T.ID, sheets: [CSSSheet],
                                      size: Size2D, lengths: CSSLengthContext,
                                      box: Rect2D, color: ColorValue) throws {
    let cascade = try CSSCascade(sheets: sheets, profile: .xhtml, viewport: size)
    let style = try cascade.style(for: id, in: tree)
    _ = try style.border().radii(in: box, context: lengths)
    for layer in try style.background().layers {
        if case .gradient(let g) = layer.image {
            _ = try g.brush(in: box, context: lengths, current: color)
        }
    }
}

func projectSample(_ projection: TextProjection, input: SwiftGraphicsCore.TextRange,
                   page: BookPage, point: Point2D, scene: SVGScene) throws {
    for range in try projection.forward(input, affinity: .downstream) {
        _ = try projection.reverse(range, affinity: .upstream)
    }
    _ = try page.projection.hitTest(point)
    if let hit = scene.hitTest(point), let source = hit.text?.sources.first {
        _ = try scene.selection(source, in: hit.instance)
    }
}

#if !SYSTEM_ONLY
import SwiftMVG
import SVGMVGRenderer
import EBookMVGRenderer
import Metal

func vectorSample(_ device: any MTLDevice, scene: SVGScene, spread: PageSpread,
                  request: RenderRequest, budget: MVGBudget) async throws {
    let list = try SVGRecorder.record(scene)
    let renderer = try MVGRenderer(device: device, budget: budget)
    let compiled = try await renderer.compile(list)
    _ = try compiled.intersecting(scene.bounds)
    let prepared = try await renderer.prepare(compiled, request: request)
    let ticket = try await renderer.submit(prepared)
    _ = try await ticket.result()
    let primary = VectorBackend(renderer: renderer, request: request)
    let secondary = try SystemBackend(scale: 2, maxBytes: 1 << 26)
    _ = try await SpreadRenderer.render(spread, primary: primary, secondary: secondary)
    await renderer.trim()
}
#endif
