import GraphicsCore
import EBookLayout
import EBookStyles

/// Fixed pages laid out by the same host geometry used for pan, panels and spread navigation.
/// The origin places the top-left of the page crop, not the uncropped physical page.
@_spi(Reader) public struct EBookFixedViewportSnapshot: Sendable {
    public struct Placement: Sendable {
        public let page: EBookFixedPageSnapshot
        public let anchor: Point2D
        public var region: Rect2D { Rect2D(origin: anchor, size: page.pageCrop.size) }
        public init(page: EBookFixedPageSnapshot, anchor origin: Point2D) {
            self.page = page
            self.anchor = origin
        }
    }

    public let placements: [Placement]
    public let pageCrop: Rect2D
    package let viewport: EBookArtworkSurface.Viewport

    public init(placements: [Placement], bounds crop: Rect2D, pixelsPerPoint: Double = 1) throws {
        guard !placements.isEmpty, crop.minX.isFinite, crop.minY.isFinite, crop.width > 0, crop.height > 0,
              crop.maxX.isFinite, crop.maxY.isFinite, placements.allSatisfy({ $0.region.maxX.isFinite && $0.region.maxY.isFinite })
        else { throw EBookError.invalidConfiguration }
        self.pageCrop = crop
        viewport = try .init(bounds: Rect2D(origin: .zero, size: crop.size), crop: nil, pixelsPerPoint: pixelsPerPoint)
        self.placements = placements.compactMap { item in
            guard !crop.intersection(item.region).isEmpty else { return nil }
            return Placement(page: item.page, anchor: Point2D(x: item.anchor.x - crop.minX, y: item.anchor.y - crop.minY))
        }
    }

    public func locatePoint(_ point: Point2D) -> (page: EBookFixedPageSnapshot, pagePoint: Point2D)? {
        guard viewport.crop.contains(point) else { return nil }
        for item in placements.reversed() where item.region.contains(point) {
            if let local = item.page.pagePoint(atPosition: Point2D(x: point.x - item.anchor.x, y: point.y - item.anchor.y)) {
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
    public let selectionBoxes: [Rect2D]
    public let highlightBoxes: [[Rect2D]]
    public let selectionCFI: String?
    public let spineIndex: Int
    public let pageIndex: Int
    public var pageCrop: Rect2D { surface.crop }
    public var pixelsPerPoint: Double { surface.pixelsPerPoint }

    /// Returns nil when the page needs the existing native drawing path.
    public init?(_ page: EBookNativePage, region crop: Rect2D? = nil, pixelsPerPoint: Double = 1) throws {
        try Task.checkCancellation()
        guard page.isValid else { throw EBookError.invalidIndex }
        guard !page.tableOnly else { return nil }
        let bounds = Rect2D(origin: .zero, size: page.layout.pages[page.index].artworkSize)
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        do {
            let artwork = try page.layout.fixedArtwork(onPage: page.index, fillsPaper: page.fillsPaper,
                                                       selection: page.selection, highlights: page.highlights, rubyMatch: page.rubyMatch)
            spineIndex = page.layout.chapter.spineIndex
            pageIndex = page.index
            selectionBoxes = page.selection.map { viewport.localRects(page.layout.selectionBoxes(for: $0, onPage: page.index)) } ?? []
            selectionCFI = page.selection.flatMap(page.layout.chapter.selector)
            highlightBoxes = page.highlights.map { viewport.localRects(page.layout.selectionBoxes(for: $0.range, onPage: page.index)) }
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

    public func link(atPosition point: Point2D) -> EBookChapter.Link? {
        pagePoint(atPosition: point).flatMap(surface.artwork.link(atPagePoint:))
    }

    public func imagePoint(atPosition point: Point2D) -> LayoutPagePoint? {
        let paper = surface.artwork.paper
        guard let page = pagePoint(atPosition: point), paper.contains(page) else { return nil }
        return LayoutPagePoint(x: (page.x - paper.minX) / paper.width, y: (page.y - paper.minY) / paper.height)
    }

    public func pagePoint(atPosition point: Point2D) -> Point2D? {
        let page = Point2D(x: point.x + pageCrop.minX, y: point.y + pageCrop.minY)
        return pageCrop.contains(page) ? page : nil
    }
}
