#if os(macOS)
import AppKit
import PDFViewer
@_spi(PDFRendering) import PDFCore
import GraphicsCore

extension ReaderPDFNavigationView {
    func revisionViewportImage(hiding replacement: (page: PDFPage, body: PDFPage)? = nil,
                               moving image: (pixels: CGImage, frame: CGRect)? = nil) -> CGImage? {
        guard window != nil, bounds.width > 0, bounds.height > 0, let document else { return nil }
        let pages = visiblePages.filter { $0.document === document }
        guard !pages.isEmpty else { return nil }
        let scene = pageScene(viewport: bounds.size, pages: pages,
                              rectangles: pages.map { visibleSlideRect(for: $0) }, replacement: replacement, moving: image)
        return scene.snapshot(scale: window?.backingScaleFactor ?? 1, maximumDimension: 3072)
    }

    func imageDragBackground(on page: PDFPage, body: PDFPage, region: CGRect) -> (CGImage, CGRect)? {
        let paper = visibleSlideRect(for: page)
        let area = visibleSlideRect(for: page, region: region).intersection(CGRect(origin: .zero, size: bounds.size))
        guard !area.isEmpty, !area.isNull else { return nil }
        let box = displayBox
        let frame = paper.offsetBy(dx: -area.minX, dy: -area.minY)
        let foreground = screenAnnotations(on: page)
        let preview = page.readerPreview(box: box, body: body, foreground: foreground)
        let scene = ReaderPageTurnScene(viewport: area.size, background: ReaderPageTurnScene.color(backgroundColor.cgColor)) { canvas, scale in
            try preview.draw(into: &canvas, frame: ReaderPageTurnScene.pixelFrame(frame, scale: scale))
        }
        guard let pixels = scene.snapshot(scale: window?.backingScaleFactor ?? 1, maximumDimension: 3072) else { return nil }
        return (pixels, area)
    }

    private func pageScene(viewport: CGSize, pages: [PDFPage], rectangles: [CGRect],
                           replacement: (page: PDFPage, body: PDFPage)? = nil,
                           moving image: (pixels: CGImage, frame: CGRect)? = nil) -> ReaderPageTurnScene {
        let box = displayBox
        let previews = zip(pages, rectangles).map { page, rect in
            let body = replacement.flatMap { $0.page === page ? $0.body : nil }
            return (page.readerPreview(box: box, body: body, foreground: screenAnnotations(on: page)), rect)
        }
        let moving = image.flatMap { image in (try? PDFPlatformImage.pixels(image.pixels)).map { ($0, image.frame) } }
        return ReaderPageTurnScene(viewport: viewport, background: ReaderPageTurnScene.color(backgroundColor.cgColor)) { canvas, scale in
            for (preview, rect) in previews where !rect.isEmpty {
                try preview.draw(into: &canvas, frame: ReaderPageTurnScene.pixelFrame(rect, scale: scale))
            }
            if let (pixels, frame) = moving {
                try canvas.draw(pixels, in: ReaderPageTurnScene.pixelFrame(frame, scale: scale))
            }
        }
    }

    private func visibleSlideRect(for page: PDFPage, region: CGRect? = nil) -> CGRect {
        let rect = convert(region ?? page.bounds(for: displayBox), from: page).standardized
        let top = isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
        return CGRect(x: rect.minX - bounds.minX, y: top, width: rect.width, height: rect.height)
    }

}
#endif
