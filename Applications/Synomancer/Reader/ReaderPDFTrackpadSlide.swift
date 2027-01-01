#if os(macOS)
import AppKit
import PDFViewer
@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) import GraphicsCore

extension ReaderPDFNavigationView {
    func revisionViewportPixels(hiding replacement: (page: PDFPage, body: PDFPage)? = nil,
                                moving image: (pixels: RasterPixels, frame: CGRect)? = nil) -> RasterPixels? {
        guard let window, bounds.width > 0, bounds.height > 0, let document else { return nil }
        let pages = visiblePages.filter { $0.document === document }
        guard !pages.isEmpty else { return nil }
        let box = displayBox
        let previews = pages.map { page in
            let body = replacement.flatMap { $0.page === page ? $0.body : nil }
            let preview = page.readerPreview(box: box, body: body, foreground: screenAnnotations(on: page))
            return (preview, visibleSlideRect(for: page))
        }
        let scene = ReaderPageTurnScene(viewport: bounds.size,
                                       background: ReaderPageTurnScene.color(backgroundColor.cgColor)) { canvas, scale in
            for (preview, rect) in previews where !rect.isEmpty {
                try preview.draw(into: &canvas, frame: ReaderPageTurnScene.pixelFrame(rect, scale: scale))
            }
            if let image, !image.frame.isEmpty {
                try canvas.draw(image.pixels, in: ReaderPageTurnScene.pixelFrame(image.frame, scale: scale))
            }
        }
        return try? scene.pixels(scale: window.backingScaleFactor, maximumDimension: 3072)
    }

    func imageDragBackground(on page: PDFPage, body: PDFPage, region: CGRect) -> (RasterPixels, CGRect)? {
        let paper = visibleSlideRect(for: page)
        let area = visibleSlideRect(for: page, region: region).intersection(CGRect(origin: .zero, size: bounds.size))
        let preview = page.readerPreview(box: displayBox, body: body, foreground: screenAnnotations(on: page))
        return ReaderPageTurnScene.pagePixels(preview, frame: paper, visible: area,
            scale: window?.backingScaleFactor ?? 1, background: ReaderPageTurnScene.color(backgroundColor.cgColor),
            maximumDimension: 3072)
    }

    private func visibleSlideRect(for page: PDFPage, region: CGRect? = nil) -> CGRect {
        let rect = convert(region ?? page.bounds(for: displayBox), from: page).standardized
        let top = isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
        return CGRect(x: rect.minX - bounds.minX, y: top, width: rect.width, height: rect.height)
    }

}
#endif
