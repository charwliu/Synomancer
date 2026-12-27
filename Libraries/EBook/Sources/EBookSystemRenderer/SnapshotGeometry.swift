import CoreGraphics
import GraphicsCore
import EBookLayout
import EBookStyles
@_spi(Reader) import EBook

// Convert at the host view boundary. Page capture and hit testing use GraphicsCore.
extension Point2D {
    var cg: CGPoint { .init(x: x, y: y) }
}

extension Rect2D {
    var cg: CGRect { .init(origin: origin.cg, size: .init(width: width, height: height)) }
}

@_spi(Reader) public extension EBookFixedPageSnapshot {
    var crop: CGRect { pageCrop.cg }
    var selectionRects: [CGRect] { selectionBoxes.map { $0.cg } }
    var highlightRects: [[CGRect]] { highlightBoxes.map { $0.map { $0.cg } } }
    init?(_ page: EBookNativePage, crop: CGRect?, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(page, region: crop?.pageRect, pixelsPerPoint: pixelsPerPoint)
    }
    func link(at point: CGPoint) -> EBookChapter.Link? { link(atPosition: point.pagePoint) }
    func imagePoint(at point: CGPoint) -> LayoutPagePoint? { imagePoint(atPosition: point.pagePoint) }
    func pagePoint(at point: CGPoint) -> CGPoint? { pagePoint(atPosition: point.pagePoint)?.cg }
}

@_spi(Reader) public extension EBookTextPageSnapshot {
    var crop: CGRect { pageCrop.cg }
    var selectionRects: [CGRect] { selectionBoxes.map { $0.cg } }
    var highlightRects: [[CGRect]] { highlightBoxes.map { $0.map { $0.cg } } }
    init?(_ page: EBookNativePage, crop: CGRect?, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(page, region: crop?.pageRect, pixelsPerPoint: pixelsPerPoint)
    }
}

@_spi(Reader) public extension EBookTextSpreadSnapshot {
    var crop: CGRect { pageCrop.cg }
    func locate(_ point: CGPoint) -> Position? { locatePoint(point.pagePoint) }
    init?(leading: EBookNativePage, following: EBookNativePage, crop: CGRect?, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(leading: leading, following: following, region: crop?.pageRect, pixelsPerPoint: pixelsPerPoint)
    }
}

@_spi(Reader) public extension EBookFixedViewportSnapshot {
    var crop: CGRect { pageCrop.cg }
    func locate(_ point: CGPoint) -> (page: EBookFixedPageSnapshot, pagePoint: CGPoint)? {
        locatePoint(point.pagePoint).map { ($0.page, $0.pagePoint.cg) }
    }
    init(placements: [Placement], viewport: CGRect, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(placements: placements, bounds: viewport.pageRect, pixelsPerPoint: pixelsPerPoint)
    }
}

@_spi(Reader) public extension EBookTextViewportSnapshot {
    var crop: CGRect { pageCrop.cg }
    func locate(_ point: CGPoint) -> Position? { locatePoint(point.pagePoint) }
    init(pages: [EBookTextPageSnapshot], leadingOffset: CGFloat, size: CGSize, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(pages: pages, leadingOffset: leadingOffset, extent: size.pageSize, pixelsPerPoint: pixelsPerPoint)
    }
    init(placements: [Placement], viewport: CGRect, pixelsPerPoint: CGFloat = 1) throws {
        try self.init(placements: placements, bounds: viewport.pageRect, pixelsPerPoint: pixelsPerPoint)
    }
}

@_spi(Reader) public extension EBookTextViewportSnapshot.Fragment {
    var selectionRects: [CGRect] { selectionBoxes.map { $0.cg } }
    var highlightRects: [[CGRect]] { highlightBoxes.map { $0.map { $0.cg } } }
    var frame: CGRect { region.cg }
    var visiblePageRect: CGRect { visibleRegion.cg }
    var visibleTableContentRect: CGRect? { visibleTableRegion?.cg }
}

@_spi(Reader) public extension EBookTextSpreadSnapshot.Leaf {
    var selectionRects: [CGRect] { selectionBoxes.map { $0.cg } }
    var highlightRects: [[CGRect]] { highlightBoxes.map { $0.map { $0.cg } } }
    var frame: CGRect { region.isEmpty ? .null : region.cg }
}

@_spi(Reader) public extension EBookTextSpreadSnapshot.Position {
    var pagePoint: CGPoint { pagePosition.cg }
    var tablePoint: CGPoint? { tablePosition?.cg }
}

@_spi(Reader) public extension EBookTextViewportSnapshot.Position {
    var pagePoint: CGPoint { pagePosition.cg }
    var tablePoint: CGPoint? { tablePosition?.cg }
}

@_spi(Reader) public extension EBookTextViewportSnapshot.Placement {
    var origin: CGPoint { anchor.cg }
    init(page: EBookTextPageSnapshot, origin: CGPoint) { self.init(page: page, anchor: origin.pagePoint) }
}

@_spi(Reader) public extension EBookFixedViewportSnapshot.Placement {
    var origin: CGPoint { anchor.cg }
    init(page: EBookFixedPageSnapshot, origin: CGPoint) { self.init(page: page, anchor: origin.pagePoint) }
    var frame: CGRect { region.cg }
}

extension Size2D {
    var cg: CGSize { .init(width: width, height: height) }
}
extension CGPoint {
    var pagePoint: Point2D { .init(x: x, y: y) }
}
extension CGSize {
    var pageSize: Size2D { .init(width: width, height: height) }
}
extension CGRect {
    var pageRect: Rect2D { isNull ? .zero : .init(origin: origin.pagePoint, size: size.pageSize) }
}
