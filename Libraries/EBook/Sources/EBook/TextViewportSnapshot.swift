import GraphicsCore
import EBookLayout

/// One visible region of a text scroll stack. Page captures can be
/// reused across viewport moves. Coordinates are in scroll content points.
@_spi(Reader) public struct EBookTextViewportSnapshot: Sendable {
    public struct Placement: Sendable {
        public let page: EBookTextPageSnapshot
        /// The origin of the uncropped page in scroll content coordinates.
        public let anchor: Point2D

        public init(page: EBookTextPageSnapshot, anchor origin: Point2D) {
            self.page = page
            self.anchor = origin
        }

        fileprivate var frame: Rect2D { page.pageCrop.offsetBy(dx: anchor.x, dy: anchor.y) }
    }

    public struct Fragment: Sendable {
        public let placement: Placement
        /// The visible portion of this page, in its original page coordinates.
        public let visibleRegion: Rect2D
        /// The visible portion of this page, measured from the viewport origin.
        public let region: Rect2D

        /// Exposed portion in the table's unscrolled fragment coordinates.
        public var visibleTableRegion: Rect2D? {
            guard let table = placement.page.tableViewport else { return nil }
            let exposed = table.localBounds(visibleRegion)
            return exposed.isEmpty ? nil : exposed
        }

        public var selectionBoxes: [Rect2D] { visibleRects(placement.page.selectionBoxes) }
        public var highlightBoxes: [[Rect2D]] { placement.page.highlightBoxes.map(visibleRects) }

        package var originInViewport: Point2D {
            Point2D(x: region.minX - visibleRegion.minX, y: region.minY - visibleRegion.minY)
        }

        private func visibleRects(_ rects: [Rect2D]) -> [Rect2D] {
            let page = placement.page
            let origin = originInViewport
            return rects.compactMap { rect in
                let visible = rect.offsetBy(dx: page.pageCrop.minX, dy: page.pageCrop.minY).intersection(visibleRegion)
                guard !visible.isEmpty else { return nil }
                return visible.offsetBy(dx: origin.x, dy: origin.y)
            }
        }
    }

    public struct Position: Sendable {
        public let page: EBookTextPageSnapshot
        public let pagePosition: Point2D

        /// Use this for tableHit without applying the outer scroll offset twice.
        public var tablePosition: Point2D? { page.tableViewport?.localPoint(pagePosition) }
    }

    package let viewport: EBookArtworkSurface.Viewport
    public let fragments: [Fragment]
    public let pageCrop: Rect2D
    public var pixelsPerPoint: Double { viewport.pixelsPerPoint }

    /// Stack consecutive captured pages in reading order. The offset is measured from
    /// the first crop's leading edge, even when a whole page contains only a horizontal inset.
    public init(pages: [EBookTextPageSnapshot], leadingOffset: Double, extent size: Size2D,
                pixelsPerPoint: Double = 1) throws {
        guard let mode = pages.first?.writingMode, leadingOffset.isFinite else {
            throw EBookError.invalidConfiguration
        }
        var cursor: Double = 0
        var placements: [Placement] = []
        placements.reserveCapacity(pages.count)
        for page in pages {
            try Task.checkCancellation()
            let crop = page.pageCrop
            let origin: Point2D
            switch mode {
            case .horizontal:
                origin = Point2D(x: -crop.minX, y: cursor - crop.minY)
                cursor += crop.height
            case .verticalLeftToRight:
                origin = Point2D(x: cursor - crop.minX, y: -crop.minY)
                cursor += crop.width
            case .verticalRightToLeft:
                origin = Point2D(x: -cursor - crop.maxX, y: -crop.minY)
                cursor += crop.width
            }
            placements.append(Placement(page: page, anchor: origin))
        }
        let start: Point2D = switch mode {
        case .horizontal: Point2D(x: 0, y: leadingOffset)
        case .verticalLeftToRight: Point2D(x: leadingOffset, y: 0)
        case .verticalRightToLeft: Point2D(x: -leadingOffset - size.width, y: 0)
        }
        try self.init(placements: placements, bounds: Rect2D(origin: start, size: size), pixelsPerPoint: pixelsPerPoint)
    }

    /// Pass all pages that can enter this visible region, in reading order.
    /// The input page crops must not overlap along the scroll axis.
    public init(placements: [Placement], bounds viewport: Rect2D, pixelsPerPoint: Double = 1) throws {
        try Task.checkCancellation()
        let surface = try EBookArtworkSurface.Viewport(bounds: Rect2D(origin: .zero, size: viewport.size),
                                                       crop: nil, pixelsPerPoint: pixelsPerPoint)
        guard viewport.minX.isFinite, viewport.maxX.isFinite, viewport.minY.isFinite, viewport.maxY.isFinite
        else { throw EBookError.invalidConfiguration }
        var fragments: [Fragment] = []
        let mode = placements.first?.page.writingMode ?? .horizontal
        var previousEnd = -Double.infinity
        for placement in placements {
            try Task.checkCancellation()
            let frame = placement.frame
            // Compare edges along the reading direction, keeping physical coordinates for drawing and hits.
            let (start, end) = switch mode {
            case .horizontal: (frame.minY, frame.maxY)
            case .verticalLeftToRight: (frame.minX, frame.maxX)
            case .verticalRightToLeft: (-frame.maxX, -frame.minX)
            }
            guard placement.page.writingMode == mode, start >= previousEnd,
                  frame.minX.isFinite, frame.maxX.isFinite, frame.minY.isFinite, frame.maxY.isFinite
            else { throw EBookError.invalidConfiguration }
            previousEnd = end
            let visible = frame.intersection(viewport)
            guard !visible.isEmpty else { continue }
            let pageRect = visible.offsetBy(dx: -placement.anchor.x, dy: -placement.anchor.y)
            let viewportRect = visible.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            fragments.append(Fragment(placement: placement, visibleRegion: pageRect, region: viewportRect))
        }
        self.viewport = surface
        self.pageCrop = viewport
        self.fragments = fragments
    }

    public func locatePoint(_ viewportPoint: Point2D) -> Position? {
        guard let fragment = fragments.first(where: { $0.region.contains(viewportPoint) }) else { return nil }
        let origin = fragment.originInViewport
        return Position(page: fragment.placement.page,
                        pagePosition: Point2D(x: viewportPoint.x - origin.x, y: viewportPoint.y - origin.y))
    }
}
