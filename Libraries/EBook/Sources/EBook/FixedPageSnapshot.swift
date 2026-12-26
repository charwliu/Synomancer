import CoreGraphics
import EBookLayout
import EBookStyles

/// A single fixed page with its author artwork and hit geometry captured during layout.
/// Coordinates accepted by the hit methods are viewport points, independent of pixel scale.
@_spi(Reader) public struct EBookFixedPageSnapshot: Sendable {
    package let surface: EBookArtworkSurface
    public var crop: CGRect { surface.crop }
    public var pixelsPerPoint: CGFloat { surface.pixelsPerPoint }

    /// Returns nil when the page needs the existing native drawing path.
    public init?(_ page: EBookNativePage, crop: CGRect? = nil, pixelsPerPoint: CGFloat = 1) throws {
        try Task.checkCancellation()
        guard page.isValid else { throw EBookError.invalidIndex }
        guard !page.tableOnly, page.selection == nil, page.highlights.isEmpty, page.rubyMatch == nil else { return nil }
        let bounds = CGRect(origin: .zero, size: page.layout.pages[page.index].size)
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        do {
            let artwork = try page.layout.fixedArtwork(onPage: page.index, fillsPaper: page.fillsPaper)
            surface = EBookArtworkSurface(artwork: artwork, viewport: viewport)
        } catch EBookPageArtwork.ArtworkError.unsupported {
            return nil
        } catch EBookPageArtwork.ArtworkError.capacity {
            return nil
        } catch EBookError.missingResource {
            return nil
        }
        try Task.checkCancellation()
    }

    public func link(at point: CGPoint) -> EBookChapter.Link? {
        pagePoint(at: point).flatMap(surface.artwork.link)
    }

    public func imagePoint(at point: CGPoint) -> LayoutPagePoint? {
        let paper = surface.artwork.paper
        guard let page = pagePoint(at: point), paper.contains(page) else { return nil }
        return LayoutPagePoint(x: (page.x - paper.minX) / paper.width, y: (page.y - paper.minY) / paper.height)
    }

    private func pagePoint(at point: CGPoint) -> CGPoint? {
        let page = CGPoint(x: point.x + crop.minX, y: point.y + crop.minY)
        return crop.contains(page) ? page : nil
    }
}
