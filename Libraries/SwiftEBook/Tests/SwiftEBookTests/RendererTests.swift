@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer
import SwiftEBook
import XCTest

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

private struct ForeignSnapshot: EBookPageSnapshot {
    let request: EBookRenderRequest
    var interaction: any EBookInteractionMap { request.page.interaction }
    let pageToViewport = CGAffineTransform.identity
}

private func request(dirty: [CGRect]? = nil) throws -> EBookRenderRequest {
    let page = Page(readingLeaves: [])
    var viewport = EBookViewport(crop: CGRect(x: 10, y: 20, width: 20, height: 20))
    viewport.pixelsPerPoint = 3
    var options = EBookRenderOptions(viewport: viewport)
    options.targetSize = CGSize(width: 40, height: 40)
    options.dirtyRects = dirty
    return try EBookRenderRequest(page: page, revision: .init(content: "r", layout: page.layoutID,
                                                             appearance: 1, overlay: 2), options: options)
}

final class RendererTests: XCTestCase {
    func testSystemClipAndContextRestoration() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        context.translateBy(x: 1, y: 2)
        context.textMatrix = .init(scaleX: 3, y: 4)
        let initial = context.ctm
        let clip = context.boundingBoxOfClipPath
        let renderer = SystemPageRenderer()
        let rect = CGRect(x: 11, y: 25, width: 3, height: 8)
        let snapshot = try EBookSystemSnapshot(request: request(dirty: [rect])) { canvas in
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
