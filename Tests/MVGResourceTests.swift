import GraphicsCore
import GraphicsCoreHB
import SVGHBRenderer
import MVG
import Metal
import SVG
import SVGMVGRenderer

private func recordHarfBuzz(_ source: SVGDocument, text: String, request: FontRequest) throws {
    let fonts = try HBSystemFonts.shared.fonts(for: text, families: request.descriptor.families)
    _ = try VectorPath.text(text, request: request, fonts: fonts)
    _ = try SVGMVGDocument(document: source)
    _ = try SVGMVGDocument(document: source, text: SVGHarfBuzzProvider())
}

private func inspectDocument(_ scene: SVGScene, path: String) async throws {
    let document: any MVGDocument = try SVGMVGDocument(scene: scene)
    let page = try await document.page(at: 0)
    let list = try await page.displayList()
    let renderer = try MVGRenderer()
    let compiled = try await renderer.compile(list)
    precondition(compiled.listID == list.id)
    _ = try VectorPath(svgPath: path).svgPath
    _ = [MVGError.invalidResource, .missingGlyph, .invalidSubmission]
}

@MainActor
private func renderInto(_ prepared: PreparedScene, renderer: MVGRenderer, target: any MTLTexture) async throws {
    let ticket = try await renderer.submit(prepared, target: target)
    let tile = try await ticket.result()
    precondition(tile.texture === target)
}

private func record(_ context: any MVGContext, text: TextBlob, layer: MVGLayer,
                    list: DisplayList, image: ImageID, paint: GraphicsCore.Paint, matrix: Affine2D) throws {
    try context.beginLayer(layer)
    try context.draw(text: text, paint: paint)
    try context.draw(image: image, in: list.bounds)
    try context.draw(list: list, transform: matrix, opacity: 1)
    try context.endLayer()
}

private func renderPage(_ list: DisplayList, renderer: MVGRenderer, request: RenderRequest) async throws -> RenderedTile {
    let scene = try await renderer.compile(list)
    _ = try scene.intersecting(list.bounds)
    let prepared = try await renderer.prepare(scene, request: request)
    let ticket: any MVGTicket = try await renderer.submit(prepared)
    let tile = try await ticket.result()
    _ = tile.texture
    await renderer.trim()
    _ = await renderer.usage()
    return tile
}

@main
enum ResourceChecks {
    static func main() throws {
        let scope = SIMD2<UInt64>(1, 2)
        let id = try ImageID(scope: scope, key: "page", revision: 1)
        var bytes: [UInt8] = [255, 0, 0, 255]
        let image = try ImageResource(id: id, width: 1, height: 1, rowBytes: 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: bytes)
        let frozen = try ResourceTable(scope: scope, images: [image, image], fonts: nil, maxImageBytes: 4)
        bytes[0] = 0
        let page = Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 10, height: 10))
        let recorder = try MVGRecorder(bounds: page, resources: frozen)
        try recorder.draw(image: id, in: page)
        try recorder.draw(path: [.move(.init(x: 0, y: 0)), .line(.init(x: 5, y: 0)),
                                 .line(.init(x: 5, y: 5)), .close],
                          paint: .init(fill: .solid(.init(0, 0, 0))))
        let list = try recorder.finish()
        precondition(list.bounds == page && list.commandCount == 2)
        let stored = try list.resources.image(id)
        precondition(stored.bytes[0] == 255 && list.resources.imageBytes == 4)
        let stale = try ImageID(scope: scope, key: id.key, revision: 2)
        let foreign = try ImageID(scope: .zero, key: id.key, revision: 1)
        for (key, expected) in [(stale, MVGError.staleResource), (foreign, .invalidResource)] {
            let r = try MVGRecorder(bounds: page, resources: frozen)
            try r.draw(image: key, in: page)
            do {
                _ = try r.finish()
                fatalError("Unexpected image version accepted")
            } catch let error as MVGError {
                precondition(error == expected)
            }
        }

        let budget = try MVGBudget(cpuBytes: 128, gpuBytes: 256, inFlight: 3)
        precondition(budget.cpuBytes == 128 && budget.gpuBytes == 256 && budget.inFlight == 3)
        do {
            _ = try MVGBudget(cpuBytes: 0, gpuBytes: 256, inFlight: 3)
            fatalError("Invalid budget accepted")
        } catch MVGError.invalidState {}
        let request = try RenderRequest(pageToPixels: .init(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0),
            region: .init(x: -10, y: 0, width: 32, height: 32), sampling: .msaa4, text: .atlas)
        precondition(request.region.x == -10 && request.output == .sRGB)
        print("Resource table and render contract checks passed")
    }
}
