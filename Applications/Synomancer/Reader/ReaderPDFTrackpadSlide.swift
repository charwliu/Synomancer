#if os(macOS)
import AppKit
import PDFKit

extension ReaderPDFNavigationView {
    func slideScene(identity: UUID, viewport: CGSize, pages: ClosedRange<Int>, visible: Bool) -> ReaderPageTurnScene? {
        guard viewport.width > 0, viewport.height > 0, let document else { return nil }
        let pages = pages.compactMap { document.page(at: $0) }
        guard !pages.isEmpty else { return nil }
        let rects = visible ? pages.map { visibleSlideRect(for: $0) } : proposedSlideRects(for: pages, viewport: viewport)
        return pageScene(identity: identity, viewport: viewport, pages: pages, rectangles: rects)
    }

    func revisionViewportImage(hiding replacement: (page: PDFPage, body: PDFPage)? = nil,
                               moving image: (pixels: CGImage, frame: CGRect)? = nil) -> CGImage? {
        guard window != nil, bounds.width > 0, bounds.height > 0, let document else { return nil }
        let pages = visiblePages.filter { $0.document === document }
        guard !pages.isEmpty else { return nil }
        let scene = pageScene(identity: UUID(), viewport: bounds.size, pages: pages,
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
        let background = backgroundColor.cgColor
        let scene = ReaderPageTurnScene(identity: UUID(), viewport: area.size, paper: frame,
                                       paperColor: background, background: background) { context in
            Self.drawSlidePage(page, box: box, in: frame, to: context, foreground: foreground, body: body)
        }
        guard let pixels = scene.snapshot(scale: window?.backingScaleFactor ?? 1, maximumDimension: 3072) else { return nil }
        return (pixels, area)
    }

    private func pageScene(identity: UUID, viewport: CGSize, pages: [PDFPage],
                           rectangles: [CGRect], replacement: (page: PDFPage, body: PDFPage)? = nil,
                           moving image: (pixels: CGImage, frame: CGRect)? = nil) -> ReaderPageTurnScene {
        let box = displayBox
        let foreground = pages.map { screenAnnotations(on: $0) }
        let background = backgroundColor.cgColor
        let frame = CGRect(origin: .zero, size: viewport)
        return ReaderPageTurnScene(identity: identity, viewport: viewport, paper: frame,
                                   paperColor: background, background: background) { context in
            for (index, rect) in rectangles.enumerated() where rect.intersects(frame) && !rect.isEmpty {
                let page = pages[index]
                let body = replacement.flatMap { $0.page === page ? $0.body : nil }
                Self.drawSlidePage(page, box: box, in: rect, to: context, foreground: foreground[index], body: body)
            }
            if let image {
                context.saveGState()
                context.translateBy(x: image.frame.minX, y: image.frame.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image.pixels, in: CGRect(origin: .zero, size: image.frame.size))
                context.restoreGState()
            }
        }
    }

    static func drawSlidePage(_ page: PDFPage, box: PDFDisplayBox, in rect: CGRect, to context: CGContext,
                              foreground: [PDFAnnotation] = [], body: PDFPage? = nil) {
        let size = slidePageSize(page, box: box)
        guard size.width > 0, size.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: rect.width / size.width, y: -rect.height / size.height)
        let annotations: [PDFAnnotation]
        if let body {
            let displaysAnnotations = body.displaysAnnotations
            body.displaysAnnotations = false
            body.draw(with: box, to: context)
            body.displaysAnnotations = displaysAnnotations
            annotations = page.displaysAnnotations ? page.annotations.filter(\.shouldDisplay) + foreground : foreground
        } else {
            page.draw(with: box, to: context)
            annotations = foreground
        }
        for annotation in annotations {
            context.saveGState()
            annotation.draw(with: box, in: context)
            context.restoreGState()
        }
    }

    private static func slidePageSize(_ page: PDFPage, box: PDFDisplayBox) -> CGSize {
        let size = page.bounds(for: box).size
        return page.rotation.isMultiple(of: 180) ? size : CGSize(width: size.height, height: size.width)
    }

    private func visibleSlideRect(for page: PDFPage, region: CGRect? = nil) -> CGRect {
        let rect = convert(region ?? page.bounds(for: displayBox), from: page).standardized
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
