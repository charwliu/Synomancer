#if os(macOS)
import AppKit
import PDFKit

extension ReaderPDFNavigationView {
    func revisionViewportImage(hiding replacement: (page: PDFPage, body: PDFPage)? = nil,
                               moving image: (pixels: CGImage, frame: CGRect)? = nil,
                               forPageTurn: Bool = false) -> CGImage? {
        guard window != nil, bounds.width > 0, bounds.height > 0, let document else { return nil }
        let pages = visiblePages.filter { $0.document === document }
        guard !pages.isEmpty else { return nil }
        let scale = window?.backingScaleFactor ?? 1
        let rectangles = pages.map { page in
            var frame = visibleSlideRect(for: page)
            if forPageTurn { frame.origin = ReaderPageTurnMotion.pixelAligned(frame.origin, scale: scale) }
            return frame
        }
        let scene = pageScene(identity: UUID(), viewport: bounds.size, pages: pages,
                              rectangles: rectangles, replacement: replacement, moving: image, forPageTurn: forPageTurn)
        return scene.snapshot(scale: scale, maximumDimension: forPageTurn ? 4096 : 3072)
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
                           moving image: (pixels: CGImage, frame: CGRect)? = nil, forPageTurn: Bool) -> ReaderPageTurnScene {
        let box = displayBox
        let foreground = pages.map { screenAnnotations(on: $0) }
        let background = backgroundColor.cgColor
        let frame = CGRect(origin: .zero, size: viewport)
        return ReaderPageTurnScene(identity: identity, viewport: viewport, paper: frame,
                                   paperColor: background, background: background) { context in
            if forPageTurn {
                // Keep fractional glyph origins when handing the page back to PDFKit.
                context.setAllowsFontSubpixelPositioning(true)
                context.setShouldSubpixelPositionFonts(true)
                context.setShouldSubpixelQuantizeFonts(false)
            }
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

}
#endif
