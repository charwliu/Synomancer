import CoreGraphics
import CoreText
import Foundation

/// SVG used as an image has its own viewport and style scope, separate from the reading page.
final class ReaderEPUBSVGImages {
    private final class Layout {
        let page: ReaderEPUBFixedPage
        let text: CTFramesetter

        init(_ page: ReaderEPUBFixedPage, text: NSAttributedString) {
            self.page = page
            self.text = CTFramesetterCreateWithAttributedString(text)
        }
    }

    private let publication: any ReaderReflowPublication
    let resources: ReaderEPUBSVGResources
    private let layouts = NSCache<NSString, Layout>()

    init(publication: any ReaderReflowPublication) {
        self.publication = publication
        resources = ReaderEPUBSVGResources(publication: publication)
        layouts.countLimit = 16
    }

    func supports(_ reference: ReaderEPUBReference) -> Bool {
        !publication.isSVGImage(reference) || resources.image(for: reference).supported
    }

    func size(of reference: ReaderEPUBReference) -> CGSize? {
        guard case .document(_, let size) = resources.image(for: reference) else { return nil }
        return size
    }

    func hasAspectRatio(_ reference: ReaderEPUBReference) -> Bool {
        guard publication.isSVGImage(reference), case .document(let document, _) = resources.image(for: reference)
        else { return true }
        return document.hasAspectRatio
    }

    @discardableResult
    func draw(_ reference: ReaderEPUBReference, in rect: CGRect, context: CGContext, svgImageElement: Bool) -> Bool {
        guard case .document(let document, _) = resources.image(for: reference),
              let layout = layout(for: document, viewport: rect.size, svgImageElement: svgImageElement) else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        ReaderEPUBFixedPage.drawLayers(layout.page.layers, in: context) { _, range, rect, canvas in
            let bounds = CGRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height)
            let frame = CTFramesetterCreateFrame(layout.text, CFRange(location: range.lowerBound, length: range.count),
                                                 CGPath(rect: bounds, transform: nil), nil)
            canvas.saveGState()
            canvas.clip(to: rect)
            canvas.scaleBy(x: 1, y: -1)
            canvas.textMatrix = .identity
            CTFrameDraw(frame, canvas)
            canvas.restoreGState()
        }
        return true
    }

    func preview(_ reference: ReaderEPUBReference) -> CGImage? {
        guard let size = size(of: reference), max(size.width, size.height) > 0 else { return nil }
        let scale = 2048 / max(size.width, size.height)
        let width = max(1, Int(ceil(size.width * scale)))
        let height = max(1, Int(ceil(size.height * scale)))
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: scale, y: -scale)
        guard draw(reference, in: CGRect(origin: .zero, size: size), context: bitmap, svgImageElement: false),
              !Task.isCancelled else { return nil }
        return bitmap.makeImage()
    }

    private func layout(for document: ReaderEPUBSVGResources.Document, viewport: CGSize, svgImageElement: Bool) -> Layout? {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0,
              !Task.isCancelled else { return nil }
        let key = "\(document.chapter.reference.path):\(viewport.width):\(viewport.height):\(svgImageElement)" as NSString
        if let layout = layouts.object(forKey: key) { return layout }
        var appearance = ReaderWebAppearance()
        appearance.restorePublicationTypography()
        appearance.theme = .light
        guard let typography = try? ReaderEPUBTypography(chapter: document.chapter, stylesheet: document.stylesheet,
                                                          appearance: appearance),
              let page = try? ReaderEPUBFixedPage(chapter: document.chapter, css: document.stylesheet,
                text: typography.attributed, definitionText: typography.svgDefinitionText, svgTextInstance: typography.svgTextInstance,
                viewport: viewport, embeddedImage: (viewport, svgImageElement), layoutRange: { $0 },
                alternativeText: { typography.imageAlternative($0, at: $1) }, imageSize: { _ in nil }) else { return nil }
        let layout = Layout(page, text: typography.attributed)
        if !Task.isCancelled { layouts.setObject(layout, forKey: key) }
        return layout
    }
}
