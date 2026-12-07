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

    private final class RasterSize {
        let value: CGSize?

        init(_ value: CGSize?) { self.value = value }
    }

    private final class ImageTraversal {
        var active = Set<String>()
        // A subtree can contain repeated references even when none of its paths form a cycle.
        var remainingImages = 256
    }

    private let publication: any ReaderReflowPublication
    let resources: ReaderEPUBSVGResources
    private let layouts = NSCache<NSString, Layout>()
    private let rasterSizes = NSCache<NSString, RasterSize>()
    private let rasters = NSCache<NSString, CGImage>()

    init(publication: any ReaderReflowPublication) {
        self.publication = publication
        resources = ReaderEPUBSVGResources(publication: publication)
        layouts.countLimit = 16
        rasterSizes.countLimit = 256
        rasters.totalCostLimit = 32 * 1024 * 1024
        rasters.countLimit = 32
    }

    func supports(_ reference: ReaderEPUBReference) -> Bool {
        !publication.isSVGImage(reference) || resources.image(for: reference).supported
    }

    func size(of reference: ReaderEPUBReference) -> CGSize? {
        guard case .document(_, let size) = resources.image(for: reference) else { return nil }
        return size
    }

    func intrinsicSize(of reference: ReaderEPUBReference) -> ReaderEPUBImageIntrinsicSize? {
        guard publication.isSVGImage(reference), case .document(let document, _) = resources.image(for: reference) else { return nil }
        return document.intrinsicSize
    }

    func hasAspectRatio(_ reference: ReaderEPUBReference) -> Bool {
        guard publication.isSVGImage(reference), case .document(let document, _) = resources.image(for: reference)
        else { return true }
        return document.hasAspectRatio
    }

    @discardableResult
    func draw(_ reference: ReaderEPUBReference, in rect: CGRect, context: CGContext, svgImageElement: Bool) -> Bool {
        drawSVG(reference, in: rect, context: context, svgImageElement: svgImageElement, traversal: ImageTraversal())
    }

    @discardableResult
    private func drawSVG(_ reference: ReaderEPUBReference, in rect: CGRect, context: CGContext,
                         svgImageElement: Bool, traversal: ImageTraversal) -> Bool {
        guard !Task.isCancelled, rect.intersects(context.boundingBoxOfClipPath), traversal.active.count < 16,
              traversal.active.insert(reference.path).inserted else { return false }
        defer { traversal.active.remove(reference.path) }
        guard case .document(let document, _) = resources.image(for: reference),
              let layout = layout(for: document, viewport: rect.size, svgImageElement: svgImageElement) else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        ReaderEPUBFixedPage.drawLayers(layout.page.layers, in: context, scale: Self.density(in: context)) { _, range, rect, canvas in
            let bounds = CGRect(x: rect.minX, y: -rect.maxY, width: rect.width, height: rect.height)
            let frame = CTFramesetterCreateFrame(layout.text, CFRange(location: range.lowerBound, length: range.count),
                                                 CGPath(rect: bounds, transform: nil), nil)
            canvas.saveGState()
            canvas.clip(to: rect)
            canvas.scaleBy(x: 1, y: -1)
            canvas.textMatrix = .identity
            CTFrameDraw(frame, canvas)
            canvas.restoreGState()
        } drawImage: { reference, frame, canvas, _, isSVGImageElement in
            guard !Task.isCancelled, frame.intersects(canvas.boundingBoxOfClipPath),
                  traversal.remainingImages > 0 else { return }
            traversal.remainingImages -= 1
            if self.publication.isSVGImage(reference) {
                self.drawSVG(reference, in: frame, context: canvas, svgImageElement: isSVGImageElement, traversal: traversal)
            } else {
                self.drawRaster(reference, in: frame, context: canvas)
            }
        }
        return true
    }

    private static func density(in context: CGContext) -> CGFloat {
        let transform = context.ctm
        return max(hypot(transform.a, transform.b), hypot(transform.c, transform.d))
    }

    private func rasterSize(_ reference: ReaderEPUBReference) -> CGSize? {
        guard reference.fragment == nil, !Task.isCancelled else { return nil }
        let key = reference.path as NSString
        if let cached = rasterSizes.object(forKey: key) { return cached.value }
        let size = try? ReaderEPUBLayout.rasterSize(reference, in: publication)
        if !Task.isCancelled { rasterSizes.setObject(RasterSize(size), forKey: key) }
        return size
    }

    private func drawRaster(_ reference: ReaderEPUBReference, in rect: CGRect, context: CGContext) {
        guard let size = rasterSize(reference) else { return }
        let pixels = max(rect.width, rect.height) * Self.density(in: context)
        guard pixels.isFinite, pixels > 0 else { return }
        let maximum = Int(min(max(size.width, size.height), max(1, pixels.rounded(.up)), 4096))
        let key = "\(reference.path):\(maximum)" as NSString
        let image: CGImage
        if let cached = rasters.object(forKey: key) {
            image = cached
        } else {
            guard let decoded = ReaderEPUBLayout.decodedImage(reference, in: publication, maxSize: maximum) else { return }
            image = decoded
            if !Task.isCancelled { rasters.setObject(decoded, forKey: key, cost: decoded.bytesPerRow * decoded.height) }
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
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
        var references = Set<String>()
        guard let typography = try? ReaderEPUBTypography(chapter: document.chapter, stylesheet: document.stylesheet,
                                                          appearance: appearance),
              let page = try? ReaderEPUBFixedPage(chapter: document.chapter, css: document.stylesheet,
                text: typography.attributed, definitionText: typography.svgDefinitionText, svgTextInstance: typography.svgTextInstance,
                viewport: viewport, embeddedImage: (viewport, svgImageElement), layoutRange: { $0 },
                alternativeText: { typography.imageAlternative($0, at: $1) }, svgImageHasAspectRatio: hasAspectRatio,
                svgIntrinsicSize: intrinsicSize,
                imageSize: { reference in
                    guard references.contains(reference.path) || references.count < 256 else { return nil }
                    references.insert(reference.path)
                    return self.publication.isSVGImage(reference) ? self.size(of: reference) : self.rasterSize(reference)
                }) else { return nil }
        let layout = Layout(page, text: typography.attributed)
        if !Task.isCancelled { layouts.setObject(layout, forKey: key) }
        return layout
    }
}
