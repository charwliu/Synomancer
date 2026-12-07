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
              let layout = layout(for: document, reference: reference, viewport: rect.size, svgImageElement: svgImageElement) else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        layout.page.draw(in: context, scale: Self.density(in: context)) { _, range, rect, mode, canvas in
            ReaderEPUBFixedPage.drawTextFrame(range, in: rect, mode: mode, using: layout.text, context: canvas)
        } drawImage: { reference, frame, canvas, _, isSVGImageElement, sampling in
            guard !Task.isCancelled, frame.intersects(canvas.boundingBoxOfClipPath),
                  traversal.remainingImages > 0 else { return }
            traversal.remainingImages -= 1
            if self.publication.isSVGImage(reference) {
                self.drawSVG(reference, in: frame, context: canvas, svgImageElement: isSVGImageElement, traversal: traversal)
            } else {
                self.drawRaster(reference, in: frame, context: canvas, sampling: sampling)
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

    private func drawRaster(_ reference: ReaderEPUBReference, in rect: CGRect, context: CGContext,
                            sampling: ReaderEPUBImageSampling) {
        guard let size = rasterSize(reference) else { return }
        let pixels = max(rect.width, rect.height) * Self.density(in: context)
        guard pixels.isFinite, pixels > 0 else { return }
        let decodeSize = sampling.preservesSourcePixels ? 4096 : max(1, pixels.rounded(.up))
        let maximum = Int(min(max(size.width, size.height), decodeSize, 4096))
        let key = "\(reference.path):\(maximum)" as NSString
        let image: CGImage
        if let cached = rasters.object(forKey: key) {
            image = cached
        } else {
            guard let decoded = ReaderEPUBLayout.decodedImage(reference, in: publication, maxSize: maximum) else { return }
            image = decoded
            if !Task.isCancelled { rasters.setObject(decoded, forKey: key, cost: decoded.bytesPerRow * decoded.height) }
        }
        sampling.draw(image, in: rect, context: context)
    }

    func preview(_ reference: ReaderEPUBReference, fitting limit: CGSize = CGSize(width: 2048, height: 2048),
                 background: CGColor? = nil) -> CGImage? {
        guard let size = size(of: reference), size.width > 0, size.height > 0 else { return nil }
        let scale = min(limit.width / size.width, limit.height / size.height)
        guard scale.isFinite, scale > 0 else { return nil }
        let width = max(1, Int(min(limit.width, ceil(size.width * scale))))
        let height = max(1, Int(min(limit.height, ceil(size.height * scale))))
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        if let background {
            bitmap.setFillColor(background)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: scale, y: -scale)
        guard draw(reference, in: CGRect(origin: .zero, size: size), context: bitmap, svgImageElement: false),
              !Task.isCancelled else { return nil }
        return bitmap.makeImage()
    }

    private func layout(for document: ReaderEPUBSVGResources.Document, reference: ReaderEPUBReference, viewport: CGSize,
                        svgImageElement: Bool) -> Layout? {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0,
              !Task.isCancelled else { return nil }
        let key = "\(viewport.width):\(viewport.height):\(svgImageElement):\(reference.imageCacheKey)" as NSString
        if let layout = layouts.object(forKey: key) { return layout }
        var appearance = ReaderWebAppearance()
        appearance.restorePublicationTypography()
        appearance.theme = .light
        let css = ReaderEPUBCSS(embeddedSVG: document.chapter, viewport: viewport)
        var references = Set<String>()
        guard let typography = try? ReaderEPUBTypography(chapter: document.chapter, stylesheet: css,
                                                          appearance: appearance),
              let page = try? ReaderEPUBFixedPage(chapter: document.chapter, css: css,
                text: typography.attributed, definitionText: typography.svgDefinitionText, svgTextInstance: typography.svgTextInstance,
                viewport: viewport, embeddedImage: (viewport, svgImageElement), svgView: document.view, layoutRange: { $0 },
                alternativeText: { typography.imageAlternative($0, at: $1) }, svgImageHasAspectRatio: hasAspectRatio,
                svgIntrinsicSize: intrinsicSize, imageReference: resources.imageReference(_:from:),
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

/// Raster sampling for an SVG image element, applied after placement and clipping.
enum ReaderEPUBImageSampling: String {
    case auto, smooth, pixelated
    case crispEdges = "crisp-edges"
    case highQuality = "high-quality"

    static func accepts(_ value: String) -> Bool {
        resolve(value) != nil || ["inherit", "unset", "revert", "revert-layer"].contains(value.lowercased())
    }

    static func resolve(_ value: String?) -> Self? {
        guard let value = value?.lowercased() else { return nil }
        switch value {
        case "initial": return .auto
        case "optimizespeed": return .crispEdges
        case "optimizequality": return .smooth
        default: return Self(rawValue: value)
        }
    }

    var preservesSourcePixels: Bool { self == .crispEdges || self == .pixelated }

    func draw(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        let target = CGRect(origin: .zero, size: rect.size)
        switch self {
        case .auto: break
        case .smooth: context.interpolationQuality = .low
        case .highQuality: context.interpolationQuality = .high
        case .crispEdges: context.interpolationQuality = .none
        case .pixelated:
            drawPixelated(image, in: target, context: context)
            return
        }
        context.draw(image, in: target)
    }

    private func drawPixelated(_ image: CGImage, in target: CGRect, context: CGContext) {
        let transform = context.ctm
        let width = target.width * hypot(transform.a, transform.b)
        let height = target.height * hypot(transform.c, transform.d)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return }
        let stepWidth = max(1, (width / CGFloat(image.width)).rounded()) * CGFloat(image.width)
        let stepHeight = max(1, (height / CGFloat(image.height)).rounded()) * CGFloat(image.height)
        context.interpolationQuality = .none
        // Skip the intermediate at integral enlargement. Bound it for oversized authored images.
        if (abs(stepWidth - width) < 0.001 && abs(stepHeight - height) < 0.001)
            || stepWidth * stepHeight > 4_194_304 {
            context.draw(image, in: target)
            return
        }
        context.interpolationQuality = .low
        if stepWidth == CGFloat(image.width), stepHeight == CGFloat(image.height) {
            context.draw(image, in: target)
            return
        }
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let intermediate = CGContext(data: nil, width: Int(stepWidth), height: Int(stepHeight),
            bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            context.interpolationQuality = .none
            context.draw(image, in: target)
            return
        }
        intermediate.interpolationQuality = .none
        intermediate.draw(image, in: CGRect(x: 0, y: 0, width: stepWidth, height: stepHeight))
        context.draw(intermediate.makeImage() ?? image, in: target)
    }
}
