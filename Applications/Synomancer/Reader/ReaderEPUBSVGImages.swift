import CoreGraphics
import Foundation

/// SVG used as an image has its own viewport and style scope, separate from the reading page.
final class ReaderEPUBSVGImages {
    private struct Document {
        let chapter: ReaderEPUBChapter
        let stylesheet: ReaderEPUBCSS
        let size: CGSize
        let hasAspectRatio: Bool
    }

    private final class Asset {
        let document: Document?
        let supported: Bool

        init(document: Document? = nil, supported: Bool = true) {
            self.document = document
            self.supported = supported
        }
    }

    private final class Layout {
        let page: ReaderEPUBFixedPage

        init(_ page: ReaderEPUBFixedPage) { self.page = page }
    }

    private let publication: any ReaderReflowPublication
    let resources: ReaderEPUBSVGResources
    private let assets = NSCache<NSString, Asset>()
    private let layouts = NSCache<NSString, Layout>()

    init(publication: any ReaderReflowPublication) {
        self.publication = publication
        resources = ReaderEPUBSVGResources(publication: publication)
        assets.countLimit = 32
        layouts.countLimit = 16
    }

    func supports(_ reference: ReaderEPUBReference) -> Bool {
        !publication.isSVGImage(reference) || asset(for: reference).supported
    }

    func size(of reference: ReaderEPUBReference) -> CGSize? {
        asset(for: reference).document?.size
    }

    func hasAspectRatio(_ reference: ReaderEPUBReference) -> Bool {
        !publication.isSVGImage(reference) || asset(for: reference).document?.hasAspectRatio != false
    }

    @discardableResult
    func draw(_ reference: ReaderEPUBReference, in rect: CGRect, context: CGContext, svgImageElement: Bool) -> Bool {
        guard let document = asset(for: reference).document,
              let page = page(for: document, viewport: rect.size, svgImageElement: svgImageElement) else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        context.translateBy(x: rect.minX, y: rect.minY)
        ReaderEPUBFixedPage.drawLayers(page.layers, in: context)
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

    private func asset(for reference: ReaderEPUBReference) -> Asset {
        guard reference.fragment == nil else { return Asset(supported: false) }
        let key = reference.path as NSString
        if let asset = assets.object(forKey: key) { return asset }
        let value = read(reference)
        if !Task.isCancelled { assets.setObject(value, forKey: key) }
        return value
    }

    private func read(_ reference: ReaderEPUBReference) -> Asset {
        do {
            guard let resource = try resources.document(for: reference) else { return Asset() }
            let chapter = resource.chapter
            let stylesheet = resource.stylesheet
            guard let element = chapter.elements.first, let fallback = chapter.fixedPageSize else { return Asset(supported: false) }
            guard ReaderEPUBFixedPage.supports(chapter, css: stylesheet),
                  let size = ReaderEPUBFixedPage.dimensions(chapter, viewport: fallback) else { return Asset(supported: false) }
            let hasRatio = ReaderEPUBFixedPage.viewBox(element).map { !$0.isEmpty } == true || resource.hasIntrinsicDimensions
            return Asset(document: .init(chapter: chapter, stylesheet: stylesheet, size: size, hasAspectRatio: hasRatio))
        } catch ReaderEPUBError.invalidPackage {
            return Asset(supported: false)
        } catch ReaderEPUBError.resourceLimit {
            return Asset(supported: false)
        } catch {
            return Asset()
        }
    }

    private func page(for document: Document, viewport: CGSize, svgImageElement: Bool) -> ReaderEPUBFixedPage? {
        guard viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0,
              !Task.isCancelled else { return nil }
        let key = "\(document.chapter.reference.path):\(viewport.width):\(viewport.height):\(svgImageElement)" as NSString
        if let layout = layouts.object(forKey: key) { return layout.page }
        var appearance = ReaderWebAppearance()
        appearance.restorePublicationTypography()
        appearance.theme = .light
        guard let typography = try? ReaderEPUBTypography(chapter: document.chapter, stylesheet: document.stylesheet,
                                                          appearance: appearance),
              let page = try? ReaderEPUBFixedPage(chapter: document.chapter, css: document.stylesheet,
                text: typography.attributed, definitionText: typography.svgDefinitionText, svgTextInstance: typography.svgTextInstance,
                viewport: viewport, embeddedImage: (viewport, svgImageElement), layoutRange: { $0 },
                alternativeText: { typography.imageAlternative($0, at: $1) }, imageSize: { _ in nil }) else { return nil }
        if !Task.isCancelled { layouts.setObject(Layout(page), forKey: key) }
        return page
    }
}
