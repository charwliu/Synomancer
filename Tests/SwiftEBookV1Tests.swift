// External consumer of the declarations in Libraries/SwiftEBook/DESIGN.md.
import CoreGraphics
import Foundation
import SwiftEBook

#if CHECK_SYSTEM
import EBookSystemRenderer

func checkSystem(_ snapshot: any EBookPageSnapshot, in context: CGContext,
                 system: any EBookPageDrawing) throws {
    try system.draw(snapshot, in: context)
}
#endif

#if CHECK_MVG
import EBookMVGRenderer
import SwiftMVG
import CoreText
import Metal

func checkEncodedPage(_ snapshot: any EBookPageSnapshot, adapter: any EBookPageRecording,
                      renderer: any MVGMetalRendering, texture: any MTLTexture,
                      buffer: any MTLCommandBuffer) async throws -> EncodedRender {
    let compiled = try await compilePage(snapshot, adapter: adapter, renderer: renderer)
    let size = snapshot.request.viewportSize
    let density = snapshot.request.options.viewport.pixelsPerPoint
    guard let width = Int(exactly: ceil(size.width * density)), width > 0,
          let height = Int(exactly: ceil(size.height * density)), height > 0
    else { throw EBookError.invalidConfiguration }
    let canvas = PixelRect(x: 0, y: 0, width: width, height: height)
    let pixels = snapshot.pageToViewport.concatenating(
        CGAffineTransform(scaleX: density, y: density))
    let options = RenderOptions(canvas: canvas, pageToPixels: pixels, region: canvas)
    let prepared = try await renderer.prepare(compiled, options: options)
    return try renderer.encode(prepared, into: texture, commandBuffer: buffer)
}

// Both backends borrow the same display unit. The adapter owns the typed payload.
#if CHECK_SYSTEM
func checkSharedBackends(_ snapshot: any EBookFragmentSnapshot,
                         resources: any CoreTextFontBridge & MVGResourceFreezing,
                         references: MVGResourceUse, adapter: any EBookPageRecording,
                         system: any EBookPageDrawing, context: CGContext) async throws -> any MVGPage {
    try snapshot.validateFragments()
    guard resources.scopeID == snapshot.resourceScope else { throw MVGError.invalidResource }
    _ = try resources.checkedSnapshot(for: references)
    try system.draw(snapshot, in: context)
    return try await adapter.makePage(snapshot)
}
#endif

func checkFontBridge<Recorder: MVGRecording>(_ bridge: any CoreTextFontBridge,
                                            font: CTFont, line: CTLine, bounds: CGRect,
                                            recorder: Recorder.Type) throws {
    let actual = try bridge.fontID(for: font)
    _ = try bridge.metrics(for: actual)
    let adapter = try bridge.makeLayoutAdapter()
    let runs = try adapter.extract(line, lineToUser: .identity).shaped.runs
    for run in runs { _ = try bridge.metrics(for: run.font) }
    _ = try recorder.init(bounds: bounds, resources: bridge)
}

func checkMVG(_ snapshot: any EBookPageSnapshot, adapter: any EBookPageRecording,
              renderer: any MVGRendering) async throws {
    _ = try await compilePage(snapshot, adapter: adapter, renderer: renderer)
}
#endif

// Compile as a host without access to the package's internal layout nodes.
func checkReadingExtensions(book: any EBookPublication, session: any EBookPaginationSession,
                            page: any EBookPage, range: EBookRange, point: CGPoint) async throws {
    if let routes = book as? any EBookRegionNavigating,
       let paging = session as? any EBookRegionPaging {
        _ = try await routes.region(in: .pageList, at: [0])
        _ = try await routes.region(for: "sheet.svg#xywh=0,0,10,20", from: 0)
        _ = try await paging.region(at: point, on: page.id, layout: page.layoutID)
        if let address = try await routes.regionRoutes().first?.children.first?.address {
            let target = try await routes.destination(at: address)
            let unit = try await paging.displayUnit(for: target)
            _ = unit.readingLeaves.map(\.anchor)
        }
    }
    if let visible = session as? any EBookVisiblePositioning {
        _ = try await visible.visibleAnchor(on: page.id, layout: page.layoutID,
                                            in: page.bounds, preferredSpine: nil)
    }
    if let projection = book as? any EBookTextProjection {
        for fragment in try await projection.fragments(in: range) {
            for source in fragment.ranges { _ = try await book.text(in: source) }
        }
    }
    guard let objects = session as? any EBookObjectProviding else { return }
    for hit in page.interaction.hits(at: point) {
        switch hit {
        case .formula(let id), .table(let id):
            let object = try await objects.object(id: id, on: page.id, layout: page.layoutID)
            let full = object.page
            let revision = EBookRevision(content: full.contentRevision, layout: full.layoutID,
                                         appearance: 0, overlay: 0)
            let options = EBookRenderOptions(viewport: .init(crop: full.bounds))
            _ = try await session.prepare(EBookRenderRequest(page: full, revision: revision, options: options))
        default: continue
        }
    }
}

func checkReader<Opening: EBookOpening>(_ reader: Opening.Type, file: URL,
                                        anchor: EBookLocator) async throws {
    let book = try await reader.open(file)
    if let cover = book.metadata.cover {
        _ = try await book.data(for: cover.id, limit: 1 << 20)
    }
    _ = try await book.navigation(.landmarks)
    let chapter = try await book.chapter(at: anchor.spine)
    let location = try await book.resolve(anchor)
    var config = EBookLayoutConfiguration(size: CGSize(width: 1024, height: 768))
    config.columns = .double
    let local = try await chapter.paginate(config)
    if let index = local.pageIndex(containing: location) {
        let leaf = try local.page(at: index)
        let revision = EBookRevision(content: book.revision, layout: leaf.layoutID, appearance: 0, overlay: 0)
        let options = EBookRenderOptions(viewport: .init(crop: leaf.bounds))
        _ = try await local.prepare(EBookRenderRequest(page: leaf, revision: revision, options: options))
    }
    let session = try await book.pagination(config)
    let page = try await session.page(containing: location)
    if let next = try await session.nextPage(after: page.id) {
        _ = try await session.previousPage(before: next.id)
    }
    if let caret = page.interaction.caret(at: .zero) {
        let selection = try await session.select(at: caret.location, unit: .paragraph)
        for span in try await selection.spans(on: page.id) {
            _ = page.interaction.selectionRects(for: span)
        }
    }
    let revision = EBookRevision(content: book.revision, layout: page.layoutID, appearance: 0, overlay: 0)
    let options = EBookRenderOptions(viewport: .init(crop: page.bounds))
    let request = try EBookRenderRequest(page: page, revision: revision, options: options)
    _ = try await session.prepare(request)
    _ = try await session.reflow(config, preserving: anchor)
    await book.cache.trim(.warning)
    await session.close()
    await book.close()
}

#if CHECK_COORDINATOR
import EBookRenderer

private struct Snapshot: EBookPageSnapshot {
    let request: EBookRenderRequest
    var interaction: any EBookInteractionMap { request.page.interaction }
    let pageToViewport: CGAffineTransform
}

private struct Fragment: EBookDrawingFragment {
    let id: UUID
    let resourceScope: UUID
    let inkBounds: CGRect
    let overlayIDs: [UUID]
}

private struct SharedSnapshot: EBookFragmentSnapshot {
    let request: EBookRenderRequest
    let resourceScope: UUID
    let fragments: [any EBookDrawingFragment]
    let pageToViewport: CGAffineTransform
    var interaction: any EBookInteractionMap { request.page.interaction }
}

private func checkSharedFragments(_ original: EBookRenderRequest) async throws {
    let scope = UUID()
    let mark = UUID()
    let rect = CGRect(x: 0, y: 0, width: 24, height: 8)
    let body = Fragment(id: UUID(), resourceScope: scope, inkBounds: rect, overlayIDs: [])
    func make(_ generation: UInt64, _ fragments: [Fragment]) throws -> SharedSnapshot {
        let revision = EBookRevision(content: original.revision.content, layout: original.revision.layout,
                                     appearance: original.revision.appearance, overlay: generation)
        let overlay = EBookOverlay(id: mark, kind: .highlight, geometry: .region(rect),
                                   rgba: generation == 1 ? 0xFF000080 : 0x00FF0080)
        let request = try EBookRenderRequest(page: original.page, revision: revision,
                                              options: original.options, overlays: [overlay])
        let snapshot = SharedSnapshot(request: request, resourceScope: scope, fragments: fragments,
                                      pageToViewport: try request.viewportTransform())
        try snapshot.validateFragments()
        return snapshot
    }
    func highlight() -> Fragment {
        Fragment(id: UUID(), resourceScope: scope, inkBounds: rect, overlayIDs: [mark])
    }
    let first = try make(1, [highlight(), body])
    let second = try make(2, [highlight(), body])
    precondition(first.fragments[0].id != second.fragments[0].id)
    precondition(first.fragments[1].id == second.fragments[1].id)
    for invalid in [body, Fragment(id: UUID(), resourceScope: UUID(), inkBounds: rect, overlayIDs: []),
                    Fragment(id: UUID(), resourceScope: scope, inkBounds: .infinite, overlayIDs: []),
                    Fragment(id: UUID(), resourceScope: scope, inkBounds: rect, overlayIDs: [UUID()])] {
        ContractChecks.reject(.invalidConfiguration) { _ = try make(2, [body, invalid]) }
    }
    ContractChecks.reject(.invalidConfiguration) {
        let request = try EBookRenderRequest(page: second.request.page, revision: second.request.revision,
                                              options: second.request.options,
                                              overlays: second.request.overlays + second.request.overlays)
        try SharedSnapshot(request: request, resourceScope: scope, fragments: second.fragments,
                           pageToViewport: second.pageToViewport).validateFragments()
    }
    ContractChecks.reject(.invalidConfiguration) {
        try SharedSnapshot(request: second.request, resourceScope: scope, fragments: second.fragments,
                           pageToViewport: .init(scaleX: 0, y: 0)).validateFragments()
    }
    let coordinator = EBookRenderCoordinator<[UUID]>(system: { input in
        guard let page = input as? SharedSnapshot else { fatalError("Wrong snapshot") }
        precondition(page.request.revision == second.request.revision)
        precondition(page.interaction.leaves.map(\.anchor) == first.interaction.leaves.map(\.anchor))
        return page.fragments.map(\.id)
    }, mvg: { input in
        guard let page = input as? SharedSnapshot else { fatalError("Wrong snapshot") }
        try page.validateFragments()
        throw EBookFallbackReason.budget
    })
    let result = try await coordinator.render(second)
    guard case .fallback(.budget) = result.path else { fatalError("Expected budget fallback") }
    precondition(result.output == second.fragments.map(\.id))
    print("Shared fragment identity, validation and whole-unit fallback checks passed")
}

private func checkRouting(_ request: EBookRenderRequest) async throws {
    let snapshot = Snapshot(request: request, pageToViewport: try request.viewportTransform())
    let system: EBookDrawOperation<UUID> = { $0.request.page.id }
    let unused: EBookDrawOperation<UUID> = { _ in fatalError("Unexpected system fallback") }
    let direct = try await EBookRenderCoordinator(system: system).render(snapshot)
    guard case .system = direct.path else { fatalError("Expected system path") }
    let success = try await EBookRenderCoordinator(system: unused, mvg: system).render(snapshot)
    guard case .mvg = success.path else { fatalError("Expected MVG") }
    let fallback = try await EBookRenderCoordinator(system: system, mvg: { _ in
        throw EBookFallbackReason.budget
    }).render(snapshot)
    guard case .fallback(.budget) = fallback.path else { fatalError("Expected budget fallback") }
    precondition([direct.output, success.output, fallback.output].allSatisfy { $0 == request.page.id })
    do {
        _ = try await EBookRenderCoordinator(system: unused, mvg: { _ in
            throw EBookError.staleRevision
        }).render(snapshot)
        fatalError("Stale output accepted")
    } catch EBookError.staleRevision {}
    do {
        _ = try await EBookRenderCoordinator(system: unused, mvg: { _ in
            throw CancellationError()
        }).render(snapshot)
        fatalError("Cancellation ignored")
    } catch is CancellationError {}
    let task = Task {
        try await EBookRenderCoordinator(system: unused, mvg: { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            throw EBookFallbackReason.gpu
        }).render(snapshot)
    }
    do {
        _ = try await task.value
        fatalError("Cancellation before fallback ignored")
    } catch is CancellationError {}
}
#endif

private struct Leaf: EBookLeaf {
    let bounds: CGRect
    let anchor: EBookLocator
    let spans: [EBookSpan]
}

private struct Page: EBookDisplayUnit, EBookInteractionMap {
    let id = UUID()
    let sessionID = UUID()
    let layoutID = UUID()
    let contentRevision = "r"
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 600)
    let readingLeaves: [any EBookLeaf]
    var spans: [EBookSpan] { readingLeaves.flatMap { $0.spans } }
    var interaction: any EBookInteractionMap { self }
    var clusters: [any EBookTextCluster] { [] }
    var accessibility: [any EBookAccessibilityElement] { [] }
    var leaves: [any EBookBookmarkLeaf] { readingLeaves }
    func hits(at point: CGPoint) -> [EBookHitResult] { [] }
    func caret(at point: CGPoint) -> EBookCaret? { nil }
    func selectionRects(for span: EBookSpan) -> [CGRect] { [] }
}

@main
enum ContractChecks {
    static func reject(_ expected: EBookError, _ action: () throws -> Void) {
        do {
            try action()
            fatalError("Expected invalid input to fail")
        } catch let error as EBookError {
            precondition(error == expected, "Expected \(expected), got \(error)")
        } catch {
            fatalError("Expected \(expected), got \(error)")
        }
    }

    static func checkRegions() throws {
        let address = try EBookRegionAddress(revision: "r", document: "nav.xhtml",
                                             path: [1, 0, 2], mode: .detail)
        let encoded = try JSONEncoder().encode(address)
        let restored = try JSONDecoder().decode(EBookRegionAddress.self, from: encoded)
        precondition(address == restored)
        let panel = try EBookRegionAddress(revision: "r", document: "nav.xhtml",
                                           path: address.path, mode: .panel)
        precondition(panel != restored)
        for path in [[], [0], [0, -1]] {
            reject(.invalidLocator) {
                _ = try EBookRegionAddress(revision: "r", document: "nav.xhtml", path: path, mode: .panel)
            }
        }
        let invalid = Data(#"{"revision":"r","document":"nav.xhtml","path":[-1,0],"mode":"panel"}"#.utf8)
        reject(.invalidLocator) { _ = try JSONDecoder().decode(EBookRegionAddress.self, from: invalid) }

        func region(_ spine: Int, revision: String = "r", rendition: EBookRendition = .epub,
                    bounds: CGRect = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5)) throws -> EBookRegionTarget {
            let anchor = try EBookLocator(revision: revision, rendition: rendition, spineID: "p\(spine)",
                                          location: .fixed(spine: spine, normalized: .init(x: 0.5, y: 0.5)))
            return try EBookRegionTarget(anchor: anchor, normalizedBounds: bounds)
        }
        let first = try region(2)
        let pair = try EBookRegionDestination(primary: first, companion: region(1))
        precondition(pair.primary.anchor.spine == 2 && pair.companion?.anchor.spine == 1)
        for other in try [first, region(4), region(1, revision: "other"), region(1, rendition: .kf8)] {
            reject(.invalidLocator) { _ = try EBookRegionDestination(primary: first, companion: other) }
        }
        for bounds in [CGRect.zero, .infinite, CGRect(x: 0, y: 0, width: 1.1, height: 1),
                       CGRect(x: 0.5, y: 0.5, width: -0.25, height: 0.25)] {
            reject(.invalidLocator) { _ = try region(0, bounds: bounds) }
        }
        let text = try EBookLocator(revision: "r", rendition: .epub, spineID: "s",
                                    location: .text(spine: 0, utf16: 0, affinity: .downstream))
        reject(.invalidLocator) {
            _ = try EBookRegionTarget(anchor: text, normalizedBounds: first.normalizedBounds)
        }
        print("Region address, bounds and paired target checks passed")
    }

    static func main() async throws {
        try checkRegions()
        let samples: [(EBookRendition, EBookSourcePoint?)] = [
            (.epub, .epub(cfi: "epubcfi(/6/4!/4/2:8)", fragment: "intro")),
            (.kf8, .kf8(originalByte: 203, fragmentID: nil, byteInPart: 1)),
            (.kf8, .kf8(originalByte: 891, fragmentID: 12, byteInPart: 23)),
            (.mobi6, .mobi6(filepos: 127)), (.mobi6, nil)
        ]
        let text = EBookLocation.text(spine: 0, utf16: 8, affinity: .downstream)
        let fixed = EBookLocation.fixed(spine: 0, normalized: .init(x: 0.25, y: 0.6))
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var locators: [EBookLocator] = []
        for (edition, point) in samples {
            let item = try EBookLocator(revision: "r", rendition: edition, spineID: "a",
                                        location: point == nil ? fixed : text, source: point)
            let copy = try decoder.decode(EBookLocator.self, from: encoder.encode(item))
            precondition(copy == item)
            locators.append(copy)
        }
        let first = locators[0]
        let fixture = Data(#"""
        {"schemaVersion":1,"revision":"r","rendition":"epub","spineID":"a","spine":0,
         "source":{"epub":{"cfi":"epubcfi(/6/4!/4/2:8)","fragment":"intro"}},"utf16":8,"downstream":true}
        """#.utf8)
        let persisted = try decoder.decode(EBookLocator.self, from: fixture)
        precondition(persisted == first)
        let invalid: [(EBookLocation, EBookSourcePoint?)] = [
            (text, .mobi6(filepos: 8)), (text, .epub(cfi: nil, fragment: nil)),
            (.fixed(spine: 0, normalized: .init(x: 1.2, y: 0)), nil),
            (.text(spine: 0, utf16: -1, affinity: .upstream), nil)
        ]
        for (loc, source) in invalid {
            reject(.invalidLocator) { _ = try EBookLocator(revision: "r", rendition: .epub, spineID: "a",
                                          location: loc, source: source) }
        }
        let raw = try JSONSerialization.jsonObject(with: encoder.encode(first)) as! [String: Any]
        let badFields: [String: Any] = ["spine": -1, "schemaVersion": 99, "rendition": "mobi6",
                                       "normalized": [0.2, 0.3], "revision": "", "utf16": -1]
        for (key, value) in badFields {
            var changed = raw
            changed[key] = value
            let data = try JSONSerialization.data(withJSONObject: changed)
            reject(key == "schemaVersion" ? .unsupportedVersion : .invalidLocator) {
                _ = try decoder.decode(EBookLocator.self, from: data)
            }
        }
        let last = try EBookLocator(revision: "r", rendition: .epub, spineID: "b",
                                    location: .text(spine: 1, utf16: 0, affinity: .upstream))
        let range = try EBookRange(start: first, end: last)
        let copy = try decoder.decode(EBookRange.self, from: encoder.encode(range))
        precondition(range == copy)
        reject(.invalidLocator) { _ = try EBookRange(start: last, end: first) }
        reject(.invalidLocator) { _ = try EBookRange(start: first, end: locators[1]) }
        let duplicate = try EBookLocator(revision: "r", rendition: .epub, spineID: "a",
                                         location: .text(spine: 1, utf16: 0, affinity: .upstream))
        reject(.invalidLocator) { _ = try EBookRange(start: first, end: duplicate) }
        let reversed = try encoder.encode(["start": last, "end": first])
        reject(.invalidLocator) { _ = try decoder.decode(EBookRange.self, from: reversed) }
        reject(.invalidConfiguration) { _ = try EBookBudget(bytes: 0, maxInFlight: 1) }
        let page = Page(readingLeaves: [
            Leaf(bounds: CGRect(x: 0, y: 0, width: 400, height: 600), anchor: first,
                 spans: [EBookSpan(spine: 0, utf16: 8..<20), EBookSpan(spine: 1, utf16: 0..<4)])
        ])
        let rev = EBookRevision(content: "r", layout: page.layoutID, appearance: 1, overlay: 2)
        var options = EBookRenderOptions(viewport: .init(crop: page.bounds))
        let marks = page.spans.map { EBookOverlay(id: UUID(), kind: .speech, geometry: .text($0), rgba: 0xFFDD0080) }
        let request = try EBookRenderRequest(page: page, revision: rev, options: options, overlays: marks)
        precondition(request.overlays.count == 2)
        let unrelated = Page(readingLeaves: page.readingLeaves)
        reject(.staleRevision) { _ = try EBookRenderRequest(page: unrelated, revision: rev, options: options) }
        options.viewport.crop.size.width = .infinity
        reject(.invalidConfiguration) { _ = try EBookRenderRequest(page: page, revision: rev, options: options) }
        options.viewport.crop = page.bounds
        options.viewport.zoom = 0
        reject(.invalidConfiguration) { _ = try EBookRenderRequest(page: page, revision: rev, options: options) }
        // RTL spread. Chapter 1 starts on the right leaf and continues on the left.
        let spread = Page(readingLeaves: [
            Leaf(bounds: CGRect(x: 200, y: 0, width: 200, height: 600), anchor: first,
                 spans: [EBookSpan(spine: 0, utf16: 8..<20), EBookSpan(spine: 1, utf16: 0..<4)]),
            Leaf(bounds: CGRect(x: 0, y: 0, width: 200, height: 600),
                 anchor: try EBookLocator(revision: "r", rendition: .epub, spineID: "b",
                                          location: .text(spine: 1, utf16: 4, affinity: .downstream)),
                 spans: [EBookSpan(spine: 1, utf16: 4..<10)])
        ])
        precondition(spread.spans.map(\.spine) == [0, 1, 1])
        precondition(spread.interaction.leaves.map(\.anchor.spineID) == ["a", "b"])
        let image = Page(readingLeaves: [Leaf(bounds: page.bounds, anchor: locators[4], spans: [])])
        precondition(image.spans.isEmpty && image.interaction.leaves.count == 1)

        var viewport = EBookRenderOptions(viewport: .init(crop: page.bounds))
        viewport.targetSize = CGSize(width: 800, height: 600)
        func transform() throws -> CGAffineTransform {
            try EBookRenderRequest(page: page, revision: rev, options: viewport).viewportTransform()
        }
        let fit = try transform()
        precondition(fit.a == 1 && fit.tx == 200 && fit.ty == 0)
        viewport.viewport.fit = .width
        viewport.viewport.crop = CGRect(x: 50, y: 20, width: 200, height: 300)
        viewport.viewport.pixelsPerPoint = 2
        let width = try transform()
        precondition(width.a == 4 && width.tx == -200 && width.ty == -80)
        let pixels = width.concatenating(CGAffineTransform(scaleX: 2, y: 2))
        precondition(pixels.a == 8 && pixels.tx == -400 && pixels.ty == -160)
        viewport.viewport.fit = .actualSize
        viewport.viewport.zoom = 1.5
        viewport.viewport.focusedRegion = CGRect(x: 100, y: 100, width: 40, height: 20)
        let actual = try transform()
        let point = CGPoint(x: 120, y: 110)
        let center = point.applying(actual)
        precondition(actual.a == 1.5 && center == CGPoint(x: 400, y: 300))
        let restored = center.applying(actual.inverted())
        precondition(hypot(restored.x - point.x, restored.y - point.y) < 0.01)
        viewport.viewport.focusedRegion = CGRect(x: 500, y: 700, width: 10, height: 10)
        reject(.invalidConfiguration) { _ = try transform() }
        viewport.viewport.focusedRegion = nil
        viewport.targetSize = CGSize(width: CGFloat(Int.max / 2), height: 600)
        reject(.invalidConfiguration) { _ = try transform() }
        viewport.targetSize = .zero
        reject(.invalidConfiguration) { _ = try transform() }
        #if CHECK_COORDINATOR
        try await checkRouting(request)
        try await checkSharedFragments(request)
        #endif
        print("Display units, viewport geometry and renderer routing checks passed")
        print("Locator, range, budget and render request checks passed")
    }
}
