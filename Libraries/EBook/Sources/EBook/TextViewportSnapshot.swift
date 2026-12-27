import CoreGraphics
#if EBOOK_HB_ONLY
import EBookLayoutHB
#else
import EBookLayout
#endif

/// One visible region of a text scroll stack. Page captures can be
/// reused across viewport moves. Coordinates are in scroll content points.
@_spi(Reader) public struct EBookTextViewportSnapshot: Sendable {
    public struct Placement: Sendable {
        public let page: EBookTextPageSnapshot
        /// The origin of the uncropped page in scroll content coordinates.
        public let origin: CGPoint

        public init(page: EBookTextPageSnapshot, origin: CGPoint) {
            self.page = page
            self.origin = origin
        }

        fileprivate var frame: CGRect { page.crop.offsetBy(dx: origin.x, dy: origin.y) }
    }

    public struct Fragment: Sendable {
        public let placement: Placement
        /// The visible portion of this page, in its original page coordinates.
        public let visiblePageRect: CGRect
        /// The visible portion of this page, measured from the viewport origin.
        public let frame: CGRect

        /// Exposed portion in the table's unscrolled fragment coordinates.
        public var visibleTableContentRect: CGRect? {
            guard let table = placement.page.tableViewport else { return nil }
            let exposed = table.contentRect(visiblePageRect)
            return exposed.isEmpty ? nil : exposed
        }

        public var selectionRects: [CGRect] { visibleRects(placement.page.selectionRects) }
        public var highlightRects: [[CGRect]] { placement.page.highlightRects.map(visibleRects) }

        package var originInViewport: CGPoint {
            CGPoint(x: frame.minX - visiblePageRect.minX, y: frame.minY - visiblePageRect.minY)
        }

        private func visibleRects(_ rects: [CGRect]) -> [CGRect] {
            let page = placement.page
            let origin = originInViewport
            return rects.compactMap { rect in
                let visible = rect.offsetBy(dx: page.crop.minX, dy: page.crop.minY).intersection(visiblePageRect)
                guard !visible.isEmpty else { return nil }
                return visible.offsetBy(dx: origin.x, dy: origin.y)
            }
        }
    }

    public struct Position: Sendable {
        public let page: EBookTextPageSnapshot
        public let pagePoint: CGPoint

        /// Use this for tableHit without applying the outer scroll offset twice.
        public var tablePoint: CGPoint? { page.tableViewport?.contentPoint(pagePoint) }
    }

    package let viewport: EBookArtworkSurface.Viewport
    public let fragments: [Fragment]
    public let crop: CGRect
    public var pixelsPerPoint: CGFloat { viewport.pixelsPerPoint }

    /// Stack consecutive captured pages in reading order. The offset is measured from
    /// the first crop's leading edge, even when a whole page contains only a horizontal inset.
    public init(pages: [EBookTextPageSnapshot], leadingOffset: CGFloat, size: CGSize,
                pixelsPerPoint: CGFloat = 1) throws {
        guard let mode = pages.first?.writingMode, leadingOffset.isFinite else {
            throw EBookError.invalidConfiguration
        }
        var cursor: CGFloat = 0
        var placements: [Placement] = []
        placements.reserveCapacity(pages.count)
        for page in pages {
            try Task.checkCancellation()
            let crop = page.crop
            let origin: CGPoint
            switch mode {
            case .horizontal:
                origin = CGPoint(x: -crop.minX, y: cursor - crop.minY)
                cursor += crop.height
            case .verticalLeftToRight:
                origin = CGPoint(x: cursor - crop.minX, y: -crop.minY)
                cursor += crop.width
            case .verticalRightToLeft:
                origin = CGPoint(x: -cursor - crop.maxX, y: -crop.minY)
                cursor += crop.width
            }
            placements.append(Placement(page: page, origin: origin))
        }
        let start: CGPoint = switch mode {
        case .horizontal: CGPoint(x: 0, y: leadingOffset)
        case .verticalLeftToRight: CGPoint(x: leadingOffset, y: 0)
        case .verticalRightToLeft: CGPoint(x: -leadingOffset - size.width, y: 0)
        }
        try self.init(placements: placements, viewport: CGRect(origin: start, size: size), pixelsPerPoint: pixelsPerPoint)
    }

    /// Pass all pages that can enter this visible region, in reading order.
    /// The input page crops must not overlap along the scroll axis.
    public init(placements: [Placement], viewport: CGRect, pixelsPerPoint: CGFloat = 1) throws {
        try Task.checkCancellation()
        let surface = try EBookArtworkSurface.Viewport(bounds: CGRect(origin: .zero, size: viewport.size),
                                                       crop: nil, pixelsPerPoint: pixelsPerPoint)
        guard viewport.minX.isFinite, viewport.maxX.isFinite, viewport.minY.isFinite, viewport.maxY.isFinite
        else { throw EBookError.invalidConfiguration }
        var fragments: [Fragment] = []
        let mode = placements.first?.page.writingMode ?? .horizontal
        var previousEnd = -CGFloat.infinity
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
            let pageRect = visible.offsetBy(dx: -placement.origin.x, dy: -placement.origin.y)
            let viewportRect = visible.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            fragments.append(Fragment(placement: placement, visiblePageRect: pageRect, frame: viewportRect))
        }
        self.viewport = surface
        self.crop = viewport
        self.fragments = fragments
    }

    public func locate(_ viewportPoint: CGPoint) -> Position? {
        guard let fragment = fragments.first(where: { $0.frame.contains(viewportPoint) }) else { return nil }
        let origin = fragment.originInViewport
        return Position(page: fragment.placement.page,
                        pagePoint: CGPoint(x: viewportPoint.x - origin.x, y: viewportPoint.y - origin.y))
    }
}
