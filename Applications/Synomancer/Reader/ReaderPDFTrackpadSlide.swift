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
        let foreground = pages.map { screenAnnotations(on: $0) }
        let background = backgroundColor.cgColor
        let frame = CGRect(origin: .zero, size: viewport)
        return ReaderPageTurnScene(identity: identity, viewport: viewport, paper: frame,
                                   paperColor: background, background: background) { context in
            for (index, rect) in rects.enumerated() where rect.intersects(frame) && !rect.isEmpty {
                Self.drawSlidePage(pages[index], box: box, in: rect, to: context, foreground: foreground[index])
            }
        }
    }

    static func drawSlidePage(_ page: PDFPage, box: PDFDisplayBox, in rect: CGRect, to context: CGContext,
                              foreground: [PDFAnnotation] = []) {
        let size = slidePageSize(page, box: box)
        guard size.width > 0, size.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: rect.width / size.width, y: -rect.height / size.height)
        page.draw(with: box, to: context)
        for annotation in foreground {
            context.saveGState()
            annotation.draw(with: box, in: context)
            context.restoreGState()
        }
    }

    private static func slidePageSize(_ page: PDFPage, box: PDFDisplayBox) -> CGSize {
        let size = page.bounds(for: box).size
        return page.rotation.isMultiple(of: 180) ? size : CGSize(width: size.height, height: size.width)
    }

    private func visibleSlideRect(for page: PDFPage) -> CGRect {
        let rect = convert(page.bounds(for: displayBox), from: page).standardized
        let top = isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
        return CGRect(x: rect.minX - bounds.minX, y: top, width: rect.width, height: rect.height)
    }

    private func proposedSlideRects(for pages: [PDFPage], viewport: CGSize) -> [CGRect] {
        let sizes = pages.map { Self.slidePageSize($0, box: displayBox) }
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
