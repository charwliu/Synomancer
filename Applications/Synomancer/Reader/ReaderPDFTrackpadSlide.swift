#if os(macOS)
import AppKit
import PDFKit

extension ReaderPDFNavigationView {
    func slideScene(identity: UUID, viewport: CGSize, pages: ClosedRange<Int>, visible: Bool) -> ReaderPageTurnScene? {
        guard viewport.width > 0, viewport.height > 0, let document else { return nil }
        let pages = pages.compactMap { document.page(at: $0) }
        guard !pages.isEmpty else { return nil }
        let rects = visible ? pages.map(visibleSlideRect) : proposedSlideRects(for: pages, viewport: viewport)
        let box = displayBox
        let background = backgroundColor.cgColor
        let frame = CGRect(origin: .zero, size: viewport)
        let scale = min(1.5, 1500 / max(viewport.width, viewport.height))
        return ReaderPageTurnScene(identity: identity, viewport: viewport, paper: frame,
                                   paperColor: background, background: background) { context in
            for (page, rect) in zip(pages, rects) where rect.intersects(frame) && !rect.isEmpty {
                let imageScale = min(scale, 1500 / max(rect.width, rect.height))
                let size = CGSize(width: rect.width * imageScale, height: rect.height * imageScale)
                let thumbnail = page.thumbnail(of: size, for: box)
                var proposed = CGRect(origin: .zero, size: thumbnail.size)
                guard let image = thumbnail.cgImage(forProposedRect: &proposed, context: nil, hints: nil) else { continue }
                context.saveGState()
                context.translateBy(x: rect.minX, y: rect.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                context.restoreGState()
            }
        }
    }

    private func visibleSlideRect(for page: PDFPage) -> CGRect {
        let rect = convert(page.bounds(for: displayBox), from: page).standardized
        let top = isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
        return CGRect(x: rect.minX - bounds.minX, y: top, width: rect.width, height: rect.height)
    }

    private func proposedSlideRects(for pages: [PDFPage], viewport: CGSize) -> [CGRect] {
        let sizes = pages.map { page in
            let size = page.bounds(for: displayBox).size
            return page.rotation.isMultiple(of: 180) ? size : CGSize(width: size.height, height: size.width)
        }
        let rowWidth = sizes.reduce(0) { $0 + $1.width }
        let rowHeight = sizes.map(\.height).max() ?? 0
        guard rowWidth > 0, rowHeight > 0 else { return [] }
        let gap = pages.count == 2 && displaysPageBreaks ? pageBreakMargins.left + pageBreakMargins.right : 0
        let fitScale = min(max(0, viewport.width - gap) / rowWidth, viewport.height / rowHeight)
        let scale = fittedScale(for: pages[0]) ?? (autoScales ? fitScale : scaleFactor)
        let fullWidth = scale * rowWidth + gap
        var x = displaysRTL ? (viewport.width + fullWidth) / 2 : (viewport.width - fullWidth) / 2
        return sizes.map { size in
            let width = size.width * scale
            let height = size.height * scale
            let rect = CGRect(x: displaysRTL ? x - width : x, y: (viewport.height - height) / 2, width: width, height: height)
            x += displaysRTL ? -(width + gap) : width + gap
            return rect
        }
    }
}
#endif
