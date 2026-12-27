import CoreGraphics
#if EBOOK_HB_ONLY
import EBookLayoutHB
#else
import EBookLayout
#endif
import EBookStyles
import enum GraphicsCore.FontError
import enum GraphicsCore.TextIndexError

/// Fixed pages laid out by the same host geometry used for pan, panels and spread navigation.
/// The origin places the top-left of the page crop, not the uncropped physical page.
@_spi(Reader) public struct EBookFixedViewportSnapshot: Sendable {
    public struct Placement: Sendable {
        public let page: EBookFixedPageSnapshot
        public let origin: CGPoint
        public var frame: CGRect { CGRect(origin: origin, size: page.crop.size) }
        public init(page: EBookFixedPageSnapshot, origin: CGPoint) {
            self.page = page
            self.origin = origin
        }
    }

    public let placements: [Placement]
    public let crop: CGRect
    package let viewport: EBookArtworkSurface.Viewport

    public init(placements: [Placement], viewport crop: CGRect, pixelsPerPoint: CGFloat = 1) throws {
        guard !placements.isEmpty, crop.minX.isFinite, crop.minY.isFinite, crop.width > 0, crop.height > 0,
              crop.maxX.isFinite, crop.maxY.isFinite, placements.allSatisfy({ $0.frame.maxX.isFinite && $0.frame.maxY.isFinite })
        else { throw EBookError.invalidConfiguration }
        self.crop = crop
        viewport = try .init(bounds: CGRect(origin: .zero, size: crop.size), crop: nil, pixelsPerPoint: pixelsPerPoint)
        self.placements = placements.compactMap { item in
            guard crop.intersects(item.frame) else { return nil }
            return Placement(page: item.page, origin: CGPoint(x: item.origin.x - crop.minX, y: item.origin.y - crop.minY))
        }
    }

    public func locate(_ point: CGPoint) -> (page: EBookFixedPageSnapshot, pagePoint: CGPoint)? {
        guard viewport.crop.contains(point) else { return nil }
        for item in placements.reversed() where item.frame.contains(point) {
            if let local = item.page.pagePoint(at: CGPoint(x: point.x - item.origin.x, y: point.y - item.origin.y)) {
                return (item.page, local)
            }
        }
        return nil
    }
}

/// A single fixed page with its author artwork and hit geometry captured during layout.
/// Coordinates accepted by the hit methods are viewport points, independent of pixel scale.
@_spi(Reader) public struct EBookFixedPageSnapshot: Sendable {
    package let surface: EBookArtworkSurface
    public let selectionRects: [CGRect]
    public let highlightRects: [[CGRect]]
    public let selectionCFI: String?
    public let spineIndex: Int
    public let pageIndex: Int
    public var crop: CGRect { surface.crop }
    public var pixelsPerPoint: CGFloat { surface.pixelsPerPoint }

    /// Returns nil when the page needs the existing native drawing path.
    public init?(_ page: EBookNativePage, crop: CGRect? = nil, pixelsPerPoint: CGFloat = 1) throws {
        try Task.checkCancellation()
        guard page.isValid else { throw EBookError.invalidIndex }
        guard !page.tableOnly else { return nil }
        let bounds = CGRect(origin: .zero, size: page.layout.pages[page.index].size)
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        do {
            let artwork = try page.layout.fixedArtwork(onPage: page.index, fillsPaper: page.fillsPaper,
                                                       selection: page.selection, highlights: page.highlights, rubyMatch: page.rubyMatch)
            spineIndex = page.layout.chapter.spineIndex
            pageIndex = page.index
            selectionRects = page.selection.map { viewport.localRects(page.layout.selectionRects(for: $0, onPage: page.index)) } ?? []
            selectionCFI = page.selection.flatMap(page.layout.chapter.selector)
            highlightRects = page.highlights.map { viewport.localRects(page.layout.selectionRects(for: $0.range, onPage: page.index)) }
            surface = EBookArtworkSurface(artwork: artwork, viewport: viewport)
        } catch is TextIndexError {
            return nil
        } catch FontError.missingGlyph {
            return nil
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

    public func pagePoint(at point: CGPoint) -> CGPoint? {
        let page = CGPoint(x: point.x + crop.minX, y: point.y + crop.minY)
        return crop.contains(page) ? page : nil
    }
}
