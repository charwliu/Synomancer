import CoreGraphics
#if EBOOK_HB_ONLY
import EBookLayoutHB
#else
import EBookLayout
#endif

/// The two leaves of a previously laid-out chapter continuation, in reading order.
/// Rendering and hit geometry share one spread crop. Neither leaf retains its layout.
@_spi(Reader) public struct EBookTextSpreadSnapshot: Sendable {
    public struct Leaf: Sendable {
        public let spineIndex: Int
        public let pageIndex: Int
        public let pageStartCFI: String?
        /// The visible text column in spread viewport coordinates.
        public let frame: CGRect
        /// Captured independently for each leaf in original page coordinates.
        public let tableViewport: EBookLayout.TableViewport?
        public let selectionRange: Range<Int>?
        public let selectionCFI: String?
        public let selectionRects: [CGRect]
        /// One rectangle list per input highlight, in input order.
        public let highlightRects: [[CGRect]]
    }

    public struct Position: Sendable {
        public let leaf: Leaf
        /// Point in the originating chapter layout's page coordinates.
        public let pagePoint: CGPoint
        public var tablePoint: CGPoint? { leaf.tableViewport?.contentPoint(pagePoint) }
    }

    public struct SelectionEndpoint: Sendable {
        public let spineIndex: Int
        public let offset: Int
        public let cfi: String
    }

    public struct ChapterSelection: Sendable {
        public let start: SelectionEndpoint
        public let end: SelectionEndpoint
    }

    package let viewport: EBookArtworkSurface.Viewport
    public let leading: EBookTextPageSnapshot
    public let following: EBookTextPageSnapshot
    public let leaves: [Leaf]
    public let chapterSelection: ChapterSelection?
    public var crop: CGRect { viewport.crop }
    public var pixelsPerPoint: CGFloat { viewport.pixelsPerPoint }

    /// The two inputs must come from the same committed layout continuation.
    /// Unsupported pages leave the caller on its existing native drawing path.
    public init?(leading: EBookNativePage, following: EBookNativePage,
                 crop: CGRect? = nil, pixelsPerPoint: CGFloat = 1) throws {
        try Task.checkCancellation()
        guard leading.isValid, following.isValid else { throw EBookError.invalidIndex }
        let leadingPage = leading.layout.pages[leading.index]
        guard !leading.tableOnly, !following.tableOnly,
              let continuation = leadingPage.continuation,
              continuation.layout === following.layout, following.index == 0,
              leading.layout.writingMode == following.layout.writingMode,
              leadingPage.size == following.layout.pages[0].size,
              leading.layout.chapter.spineIndex < following.layout.chapter.spineIndex else { return nil }
        var firstFrame = leadingPage.illustrationBounds
        if let table = leadingPage.table { firstFrame = firstFrame.union(table.frame) }
        for image in leadingPage.floatingImages { firstFrame = firstFrame.union(image.rect) }
        for image in leadingPage.spanningImages { firstFrame = firstFrame.union(image.rect) }
        for column in leadingPage.columns { firstFrame = firstFrame.union(column.bounds) }
        for table in leadingPage.inlineTables { firstFrame = firstFrame.union(table.frame) }
        let secondFrame = continuation.frame
        let bounds = CGRect(origin: .zero, size: leadingPage.size)
        guard !firstFrame.isEmpty, !secondFrame.isEmpty, bounds.contains(firstFrame), bounds.contains(secondFrame),
              firstFrame.intersection(secondFrame).isEmpty else { return nil }
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        let companion = EBookNativePage(layout: following.layout, index: following.index,
                                         selection: following.selection, highlights: following.highlights,
                                         rubyMatch: following.rubyMatch, fillsPaper: false,
                                         tableOffset: following.tableViewport?.offset ?? 0)
        guard let first = try EBookTextPageSnapshot(leading, crop: nil, pixelsPerPoint: pixelsPerPoint,
                                                   pairedChapter: true, spreadOrigin: viewport.crop.origin),
              let next = try EBookTextPageSnapshot(companion, crop: secondFrame, pixelsPerPoint: pixelsPerPoint,
                                                  pairedChapter: false, spreadOrigin: viewport.crop.origin)
        else { return nil }
        func leaf(_ page: EBookTextPageSnapshot, index: Int, frame: CGRect) -> Leaf {
            func localRects(_ rects: [CGRect]) -> [CGRect] {
                viewport.localRects(rects.map {
                    $0.offsetBy(dx: page.crop.minX, dy: page.crop.minY).intersection(frame)
                })
            }
            let visibleFrame = frame.intersection(viewport.crop)
            return Leaf(spineIndex: page.spineIndex, pageIndex: index, pageStartCFI: page.pageStartCFI,
                        frame: visibleFrame.isEmpty ? .null :
                            visibleFrame.offsetBy(dx: -viewport.crop.minX, dy: -viewport.crop.minY),
                        tableViewport: page.tableViewport,
                        selectionRange: page.selectionRange, selectionCFI: page.selectionCFI,
                        selectionRects: localRects(page.selectionRects), highlightRects: page.highlightRects.map(localRects))
        }
        leaves = [leaf(first, index: leading.index, frame: firstFrame), leaf(next, index: following.index, frame: secondFrame)]
        if let start = first.selectionRange?.lowerBound, let end = next.selectionRange?.upperBound,
           let startCFI = leading.layout.chapter.pointSelector(at: start, affinity: .after),
           let endCFI = following.layout.chapter.pointSelector(at: end, affinity: .before) {
            chapterSelection = ChapterSelection(start: SelectionEndpoint(spineIndex: first.spineIndex, offset: start, cfi: startCFI),
                                                end: SelectionEndpoint(spineIndex: next.spineIndex, offset: end, cfi: endCFI))
        } else {
            chapterSelection = nil
        }
        try Task.checkCancellation()
        self.viewport = viewport
        self.leading = first
        self.following = next
    }

    public func locate(_ viewportPoint: CGPoint) -> Position? {
        guard let leaf = leaves.first(where: { $0.frame.contains(viewportPoint) }) else { return nil }
        return Position(leaf: leaf, pagePoint: CGPoint(x: viewportPoint.x + crop.minX, y: viewportPoint.y + crop.minY))
    }
}
