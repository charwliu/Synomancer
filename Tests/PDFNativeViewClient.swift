import AppKit
#if REFERENCE_PDFKIT
import PDFKit
#else
import PDFCore
import PDFViewer
#endif

@MainActor private final class Overlays: NSObject {
    var mounted = Set<ObjectIdentifier>()
    var removed = 0

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> NSView? { NSView(frame: .zero) }
    func pdfView(_ view: PDFView, willDisplayOverlayView overlay: NSView, for page: PDFPage) {
        mounted.insert(ObjectIdentifier(page))
    }
    func pdfView(_ view: PDFView, willEndDisplayingOverlayView overlay: NSView, for page: PDFPage) {
        mounted.remove(ObjectIdentifier(page))
        removed += 1
    }
}

#if REFERENCE_PDFKIT
extension Overlays: @preconcurrency PDFPageOverlayViewProvider {}
#else
extension Overlays: PDFPageOverlayViewProvider {}
#endif

@MainActor private final class NativeReader: PDFView {
    nonisolated override func draw(_ page: PDFPage, to context: CGContext) {
        page.draw(with: .cropBox, to: context)
    }
    override func go(to destination: PDFDestination) { super.go(to: destination) }
    override func go(to rect: CGRect, on page: PDFPage) { super.go(to: rect, on: page) }
    override func perform(_ action: PDFAction) { super.perform(action) }
    override func convert(_ point: CGPoint, from page: PDFPage) -> CGPoint { super.convert(point, from: page) }
    override func convert(_ point: CGPoint, to page: PDFPage) -> CGPoint { super.convert(point, to: page) }
    override func page(for point: CGPoint, nearest: Bool) -> PDFPage? { super.page(for: point, nearest: nearest) }
}

@MainActor private final class LinkListener: NSObject, PDFViewDelegate {
    var last: URL?
    nonisolated func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        MainActor.assumeIsolated { last = url }
    }
}

@main struct NativeViewClient {
    @MainActor static func main() {
        _ = NSApplication.shared
        let doc = PDFDocument()
        for angle in [0, 90, 180, 270] {
            let page = PDFPage()
            page.setBounds(CGRect(x: 10, y: 15, width: 180, height: 115), for: .cropBox)
            page.rotation = angle
            doc.insert(page, at: doc.pageCount)
        }
        let view = NativeReader(frame: CGRect(x: 0, y: 0, width: 416, height: 300))
        let actions = [#selector(PDFView.zoomIn(_:)), #selector(PDFView.zoomOut(_:)),
                       #selector(PDFView.goToNextPage(_:)), #selector(PDFView.goToPreviousPage(_:)),
                       #selector(PDFView.goToFirstPage(_:)), #selector(PDFView.goToLastPage(_:))]
        precondition(actions.allSatisfy { view.responds(to: $0) })
        let provider = Overlays()
        view.pageOverlayViewProvider = provider
        view.displayMode = .singlePage
        view.displayBox = .cropBox
        view.document = doc
        view.scaleFactor = 1.25
        view.layoutDocumentView()
        view.layoutSubtreeIfNeeded()
        let first = doc.page(at: 0)!
        precondition(view.document === doc && view.currentPage === first && view.documentView != nil)
        for i in 0..<doc.pageCount {
            let p = doc.page(at: i)!
            view.go(to: p)
            view.layoutSubtreeIfNeeded()
            let point = CGPoint(x: 50, y: 70)
            let mapped = view.convert(point, from: p)
            let back = view.convert(mapped, to: p)
            precondition(hypot(back.x - point.x, back.y - point.y) < 0.001)
            let box = CGRect(x: 32, y: 40, width: 55, height: 25)
            let actual = view.convert(view.convert(box, from: p), to: p)
            precondition(abs(actual.minX - box.minX) + abs(actual.minY - box.minY) < 0.001)
            precondition(abs(actual.width - box.width) + abs(actual.height - box.height) < 0.001)
            precondition(view.page(for: mapped, nearest: false) === p)
            view.annotationsChanged(on: p)
        }
        #if !REFERENCE_PDFKIT
        let listener = LinkListener()
        view.delegate = listener
        let url = URL(string: "https://example.org")!
        view.perform(PDFActionURL(url: url))
        precondition(listener.last == url)
        let active = doc.page(at: 3)!
        let square = PDFAnnotation(bounds: CGRect(x: 50, y: 45, width: 50, height: 20), forType: .square)
        square.color = .red
        square.interiorColor = .red
        active.addAnnotation(square)
        view.annotationsChanged(on: active)
        let surface = view.documentView!.subviews.first!
        let ctx = CGContext(data: nil, width: 416, height: 300, bitsPerComponent: 8, bytesPerRow: 1664,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: 300)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -surface.bounds.minX, y: -surface.bounds.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        surface.draw(surface.bounds)
        NSGraphicsContext.restoreGraphicsState()
        let rgba = ctx.data!.assumingMemoryBound(to: UInt8.self)
        let red = (0..<(416 * 300)).filter { rgba[4 * $0] > 240 && rgba[4 * $0 + 2] < 16 }.count
        precondition((1300...1700).contains(red), "unexpected overlay area \(red)")
        precondition(provider.mounted == [ObjectIdentifier(doc.page(at: 3)!)] && provider.removed >= 3)
        view.goBack(nil)
        precondition(view.currentPage === doc.page(at: 2))
        view.goForward(nil)
        precondition(view.currentPage === doc.page(at: 3))
        view.perform(PDFActionNamed(name: .firstPage))
        view.displayMode = .twoUp
        view.displaysAsBook = true
        precondition(view.visiblePages == [first])
        view.goToNextPage(nil)
        let left = doc.page(at: 1)!, right = doc.page(at: 2)!
        precondition(view.visiblePages == [left, right])
        view.displaysRTL = true
        precondition(view.convert(left.bounds(for: .cropBox), from: left).minX >
                     view.convert(right.bounds(for: .cropBox), from: right).minX)
        view.displaysRTL = false
        view.displayMode = .singlePageContinuous
        view.displayDirection = .horizontal
        view.goToLastPage(nil)
        precondition(view.visiblePages.contains(doc.page(at: 3)!))
        view.displayDirection = .vertical
        view.autoScales = true
        precondition(view.scaleFactor == view.scaleFactorForSizeToFit)
        view.scaleFactor = 3
        precondition(!view.autoScales && view.scaleFactor == 3)
        view.goToFirstPage(nil)
        precondition(view.currentPage === first && !view.canGoToPreviousPage)
        view.document = nil
        precondition(view.visiblePages.isEmpty && provider.mounted.isEmpty && !view.canGoBack)
        for path in CommandLine.arguments.dropFirst() {
            let sample = PDFDocument(url: URL(fileURLWithPath: path))!
            view.scaleFactor = 1
            view.document = sample
            let page = sample.page(at: 0)!
            let selection = page.selection(for: NSRange(location: 0, length: 1))!
            view.setCurrentSelection(selection, animate: false)
            view.scrollSelectionToVisible(nil)
            precondition(view.currentSelection === selection)
            view.clearSelection()
            precondition(view.currentSelection == nil)
            for i in 0..<min(10, sample.pageCount) {
                let target = sample.page(at: i)!
                view.go(to: target)
                let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
                let before = view.convert(center, to: target)
                view.scaleFactor *= 1.05
                let after = view.convert(center, to: target)
                precondition(hypot(before.x - after.x, before.y - after.y) < 1)
            }
            view.goToLastPage(nil)
            precondition(view.currentPage === sample.page(at: sample.pageCount - 1))
            print("Native view navigated", sample.pageCount)
        }
        #endif
    }
}
