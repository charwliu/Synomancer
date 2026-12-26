import CoreGraphics
import EBookLayout
import EBookStyles

/// A single fixed page with its author artwork and hit geometry captured during layout.
/// Coordinates accepted by the hit methods are viewport points, independent of pixel scale.
@_spi(Reader) public struct EBookFixedPageSnapshot: Sendable {
    package let artwork: EBookFixedArtwork
    public let crop: CGRect
    public let pixelsPerPoint: CGFloat
    package let pixelWidth: Int
    package let pixelHeight: Int

    /// Returns nil when the page needs the existing native drawing path.
    public init?(_ page: EBookNativePage, crop: CGRect? = nil, pixelsPerPoint: CGFloat = 1) throws {
        try Task.checkCancellation()
        guard page.isValid else { throw EBookError.invalidIndex }
        guard !page.tableOnly, page.selection == nil, page.highlights.isEmpty, page.rubyMatch == nil else { return nil }
        let bounds = CGRect(origin: .zero, size: page.layout.pages[page.index].size)
        let crop = (crop ?? bounds).intersection(bounds)
        let width = (crop.width * pixelsPerPoint).rounded(.up)
        let height = (crop.height * pixelsPerPoint).rounded(.up)
        guard pixelsPerPoint.isFinite, pixelsPerPoint > 0, !crop.isEmpty,
              crop.minX.isFinite, crop.minY.isFinite, width > 0, height > 0,
              width <= 16384, height <= 16384, width * height <= CGFloat((64 << 20) / 4),
              (crop.minX * pixelsPerPoint).isFinite, (crop.minY * pixelsPerPoint).isFinite
        else { throw EBookError.invalidConfiguration }
        do {
            artwork = try page.layout.fixedArtwork(onPage: page.index, fillsPaper: page.fillsPaper)
        } catch EBookFixedArtwork.ArtworkError.unsupported {
            return nil
        } catch EBookFixedArtwork.ArtworkError.capacity {
            return nil
        } catch EBookError.missingResource {
            return nil
        }
        try Task.checkCancellation()
        self.crop = crop
        self.pixelsPerPoint = pixelsPerPoint
        pixelWidth = Int(width)
        pixelHeight = Int(height)
    }

    public func link(at point: CGPoint) -> EBookChapter.Link? {
        pagePoint(at: point).flatMap(artwork.link)
    }

    public func imagePoint(at point: CGPoint) -> LayoutPagePoint? {
        let paper = artwork.paper
        guard let page = pagePoint(at: point), paper.contains(page) else { return nil }
        return LayoutPagePoint(x: (page.x - paper.minX) / paper.width, y: (page.y - paper.minY) / paper.height)
    }

    private func pagePoint(at point: CGPoint) -> CGPoint? {
        let page = CGPoint(x: point.x + crop.minX, y: point.y + crop.minY)
        return crop.contains(page) ? page : nil
    }
}
