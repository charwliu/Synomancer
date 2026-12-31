import GraphicsCore
import EBookLayout

/// The two leaves of a previously laid-out chapter continuation, in reading order.
/// Rendering and hit geometry share one spread crop. Neither leaf retains its layout.
@_spi(Reader) public struct EBookTextSpreadSnapshot: Sendable {
    public struct Leaf: Sendable {
        public let spineIndex: Int
        public let pageIndex: Int
        public let pageStartCFI: String?
        /// The visible text column in spread viewport coordinates.
        public let region: Rect2D
        /// Captured independently for each leaf in original page coordinates.
        public let tableViewport: EBookLayout.TableViewport?
        public let selectionRange: Range<Int>?
        public let selectionCFI: String?
        public let selectionBoxes: [Rect2D]
        /// One rectangle list per input highlight, in input order.
        public let highlightBoxes: [[Rect2D]]
    }

    public struct Position: Sendable {
        public let leaf: Leaf
        /// Point in the originating chapter layout's page coordinates.
        public let pagePosition: Point2D
        public var tablePosition: Point2D? { leaf.tableViewport?.localPoint(pagePosition) }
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

    // Set only for a full, static spread with one independent column per chapter.
    package var physicalLeadingOnLeft: Bool?
    package let viewport: EBookArtworkSurface.Viewport
    public let leading: EBookTextPageSnapshot
    public let following: EBookTextPageSnapshot
    public let leaves: [Leaf]
    public let chapterSelection: ChapterSelection?
    public var pageCrop: Rect2D { viewport.crop }
    public var pixelsPerPoint: Double { viewport.pixelsPerPoint }

    /// The two inputs must come from the same committed layout continuation.
    /// Unsupported pages leave the caller on its existing native drawing path.
    public init?(leading: EBookNativePage, following: EBookNativePage,
                 region crop: Rect2D? = nil, pixelsPerPoint: Double = 1) throws {
        try Task.checkCancellation()
        guard leading.isValid, following.isValid else { throw EBookError.invalidIndex }
        let leadingPage = leading.layout.pages[leading.index]
        guard !leading.tableOnly, !following.tableOnly,
              let continuation = leadingPage.continuation,
              continuation.layout === following.layout, following.index == 0,
              leading.layout.writingMode == following.layout.writingMode,
              leadingPage.artworkSize == following.layout.pages[0].artworkSize,
              leading.layout.chapter.spineIndex < following.layout.chapter.spineIndex else { return nil }
        let firstFrame = leadingPage.spreadRegions.reduce(leadingPage.illustrationRegion) { $0.union($1) }
        guard let secondFrame = leadingPage.continuationRegion else { return nil }
        let bounds = Rect2D(origin: .zero, size: leadingPage.artworkSize)
        guard !firstFrame.isEmpty, !secondFrame.isEmpty, bounds.contains(firstFrame), bounds.contains(secondFrame),
              firstFrame.intersection(secondFrame).isEmpty else { return nil }
        let viewport = try EBookArtworkSurface.Viewport(bounds: bounds, crop: crop, pixelsPerPoint: pixelsPerPoint)
        var companion = EBookNativePage(layout: following.layout, index: following.index,
                                         selection: following.selection, highlights: following.highlights,
                                         rubyMatch: following.rubyMatch, fillsPaper: false,
                                         tableOffset: following.tableViewport?.scrollOffset ?? 0)
        companion.linkState = following.linkState
        guard let first = try EBookTextPageSnapshot(leading, crop: nil, pixelsPerPoint: pixelsPerPoint,
                                                   pairedChapter: true, spreadOrigin: viewport.crop.origin),
              let next = try EBookTextPageSnapshot(companion, crop: secondFrame, pixelsPerPoint: pixelsPerPoint,
                                                  pairedChapter: false, spreadOrigin: viewport.crop.origin)
        else { return nil }
        func leaf(_ page: EBookTextPageSnapshot, index: Int, frame: Rect2D) -> Leaf {
            func localRects(_ rects: [Rect2D]) -> [Rect2D] {
                viewport.localRects(rects.map {
                    $0.offsetBy(dx: page.pageCrop.minX, dy: page.pageCrop.minY).intersection(frame)
                })
            }
            let visibleFrame = frame.intersection(viewport.crop)
            return Leaf(spineIndex: page.spineIndex, pageIndex: index, pageStartCFI: page.pageStartCFI,
                        region: visibleFrame.isEmpty ? .zero :
                            visibleFrame.offsetBy(dx: -viewport.crop.minX, dy: -viewport.crop.minY),
                        tableViewport: page.tableViewport,
                        selectionRange: page.selectionRange, selectionCFI: page.selectionCFI,
                        selectionBoxes: localRects(page.selectionBoxes), highlightBoxes: page.highlightBoxes.map(localRects))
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

    public func locatePoint(_ viewportPoint: Point2D) -> Position? {
        guard let leaf = leaves.first(where: { $0.region.contains(viewportPoint) }) else { return nil }
        return Position(leaf: leaf, pagePosition: Point2D(x: viewportPoint.x + pageCrop.minX, y: viewportPoint.y + pageCrop.minY))
    }
}
