import GraphicsCore
@_spi(Reader) import EBookRendering
@_spi(Reader) import EBookSystemRenderer
import EBook
import XCTest

private struct Page: EBookDisplayUnit, EBookInteractionMap {
    let id = UUID()
    let sessionID = UUID()
    let layoutID = UUID()
    let contentRevision = "r"
    let bounds = Rect2D(x: 0, y: 0, width: 400, height: 600)
    let readingLeaves: [any EBookLeaf]
    var spans: [EBookSpan] { readingLeaves.flatMap { $0.spans } }
    var interaction: any EBookInteractionMap { self }
    var clusters: [any EBookTextCluster] { [] }
    var accessibility: [any EBookAccessibilityElement] { [] }
    var leaves: [any EBookBookmarkLeaf] { readingLeaves }
    func hits(at point: Point2D) -> [EBookHitResult] { [] }
    func caret(at point: Point2D) -> EBookCaret? { nil }
    func selectionRects(for span: EBookSpan) -> [Rect2D] { [] }
}

private struct ForeignSnapshot: EBookPageSnapshot {
    let request: EBookRenderRequest
    var interaction: any EBookInteractionMap { request.page.interaction }
    let pageToViewport = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
}

private func request(dirty: [Rect2D]? = nil) throws -> EBookRenderRequest {
    let page = Page(readingLeaves: [])
    var viewport = EBookViewport(crop: Rect2D(x: 10, y: 20, width: 20, height: 20))
    viewport.pixelsPerPoint = 3
    var options = EBookRenderOptions(viewport: viewport)
    options.targetSize = Size2D(width: 40, height: 40)
    options.dirtyRects = dirty
    return try EBookRenderRequest(page: page, revision: .init(content: "r", layout: page.layoutID,
                                                             appearance: 1, overlay: 2), options: options)
}

final class RendererTests: XCTestCase {
    func testViewportEncodingAndFocusedTransform() throws {
        var options = try request().options
        options.viewport.focusedRegion = .init(x: 20, y: 25, width: 20, height: 10)
        let data = try JSONEncoder().encode(options.viewport)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["crop"] as? [[Double]], [[10, 20], [20, 20]])
        XCTAssertEqual(try JSONDecoder().decode(EBookViewport.self, from: data), options.viewport)
        let original = try request()
        let focused = try EBookRenderRequest(page: original.page, revision: original.revision, options: options)
        XCTAssertEqual(try focused.viewportTransform(), Affine2D(a: 4, b: 0, c: 0, d: 4, tx: -80, ty: -100))
    }

    func testSystemClipAndContextRestoration() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.translateBy(x: 1, y: 2)
        context.textMatrix = .init(scaleX: 3, y: 4)
        let initial = context.ctm
        let clip = context.boundingBoxOfClipPath
        let renderer = SystemPageRenderer()
        let rect = CGRect(x: 11, y: 25, width: 3, height: 8)
        let snapshot = try EBookSystemSnapshot(request: request(dirty: [.init(x: 11, y: 25, width: 3, height: 8)])) { canvas in
            XCTAssertEqual(canvas.ctm.a, 2)
            XCTAssertEqual(canvas.boundingBoxOfClipPath, rect)
            canvas.textMatrix = .identity
            throw EBookError.closed
        }
        XCTAssertThrowsError(try renderer.draw(snapshot, in: context)) {
            XCTAssertEqual($0 as? EBookError, .closed)
        }
        XCTAssertEqual(initial, context.ctm)
        XCTAssertEqual(clip, context.boundingBoxOfClipPath)
        XCTAssertEqual(context.textMatrix, CGAffineTransform(scaleX: 3, y: 4))
        let empty = try EBookSystemSnapshot(request: request(dirty: [])) { _ in XCTFail("Unexpected paint") }
        try renderer.draw(empty, in: context)
        XCTAssertThrowsError(try renderer.draw(ForeignSnapshot(request: request()), in: context)) {
            XCTAssertEqual($0 as? EBookError, .unsupportedFeature)
        }
    }

    @MainActor
    func testFallbackOnlyForBackendFailures() async throws {
        let snapshot = try ForeignSnapshot(request: request())
        let system: EBookDrawOperation<UUID> = { $0.request.page.id }
        let coordinator = EBookRenderCoordinator(system: system, mvg: { _ in throw EBookFallbackReason.budget })
        let result = try await coordinator.render(snapshot)
        guard case .fallback(.budget) = result.path else { return XCTFail("Missing fallback") }
        XCTAssertEqual(result.output, snapshot.request.page.id)
        let stale = EBookRenderCoordinator(system: system, mvg: { _ in throw EBookError.staleRevision })
        do {
            _ = try await stale.render(snapshot)
            XCTFail("Stale snapshot published")
        } catch EBookError.staleRevision {}
        let cancelled = Task {
            try await EBookRenderCoordinator<Int>(system: { _ in
                XCTFail("Unexpected fallback")
                return 0
            }, mvg: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw EBookFallbackReason.gpu
            }).render(snapshot)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled output published")
        } catch is CancellationError {}
    }
}
