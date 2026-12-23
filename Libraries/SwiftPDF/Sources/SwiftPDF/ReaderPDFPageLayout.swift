import PDFKit
#if os(iOS)
import UIKit
#endif

#if os(macOS)
public struct ReaderPDFSidebarInsets: Equatable, Sendable {
    public init(leading: CGFloat = 0, trailing: CGFloat = 0) {
        self.leading = leading
        self.trailing = trailing
    }

    public var leading: CGFloat = 0
    public var trailing: CGFloat = 0

    public func visibleWidth(in width: CGFloat) -> CGFloat {
        max(1, width - leading - trailing)
    }
}

public struct ReaderPDFSidebarPlacement: Equatable {
    public init() {}

    public private(set) var offset: CGFloat = 0
    // A center established in a region with a sidebar survives later sidebar changes.
    private var centeredOffset: CGFloat?
    private var zoomCenter: CGFloat?
    private var previousInsets = ReaderPDFSidebarInsets()
    private var retainedRightSidebarOrigin: CGFloat?
    private static let leftGap: CGFloat = 8

    public func isOpeningRightSidebar(_ insets: ReaderPDFSidebarInsets) -> Bool {
        previousInsets.trailing == 0 && insets.trailing > 0
    }

    public mutating func update(viewportWidth: CGFloat, page: CGRect, insets: ReaderPDFSidebarInsets,
                         scrollbarWidth: CGFloat = 0, centering: Bool = false) {
        let usableWidth = max(0, viewportWidth - scrollbarWidth)
        let width = min(viewportWidth, page.width)
        let base = page.width >= viewportWidth ? 0 : page.minX
        let right = max(0, usableWidth - insets.trailing)
        let left = min(insets.leading, right)
        let hasSidebar = insets.leading > 0 || insets.trailing > 0 || scrollbarWidth > 0
        let fits = right - left >= width
        let previous = previousInsets
        previousInsets = insets

        // Keep the position established by the right sidebar when it closes. A later
        // zoom or a change to the leading sidebar can establish a new position.
        if insets.trailing > 0 {
            let gap = min(Self.leftGap, (right - left) / 2)
            let origin = fits ? (left + right - width) / 2 : left + gap
            retainedRightSidebarOrigin = nil
            offset = origin - base
            centeredOffset = offset
            zoomCenter = nil
            return
        }
        if centering || previous.leading != insets.leading {
            retainedRightSidebarOrigin = nil
        } else if previous.trailing > 0 {
            retainedRightSidebarOrigin = base + offset
        }
        if let retainedRightSidebarOrigin {
            offset = retainedRightSidebarOrigin - base
            centeredOffset = offset
            zoomCenter = nil
            return
        }

        if centering { zoomCenter = (left + right) / 2 }
        let existing = base + (centeredOffset ?? 0)
        let origin: CGFloat
        if let zoomCenter, fits, zoomCenter - width / 2 >= left - 0.25, zoomCenter + width / 2 <= right + 0.25 {
            // PDFKit can change the page's origin after reporting its new scale.
            origin = zoomCenter - width / 2
        } else if !hasSidebar || (fits && centeredOffset != nil && existing >= left && existing + width <= right) {
            origin = existing
        } else if !fits {
            origin = right - width
        } else {
            origin = (left + right - width) / 2
        }
        // An oversized page can extend under the leading sidebar. Its right edge
        // still stops before the vertical scrollbar.
        let alignmentLimit = usableWidth - width
        offset = min(max(0, alignmentLimit), max(min(0, alignmentLimit), origin)) - base
        if fits && (hasSidebar || centeredOffset != nil || zoomCenter != nil) {
            centeredOffset = offset
            if zoomCenter != nil { zoomCenter = base + offset + width / 2 }
        }
    }
}
#endif

public enum ReaderPDFFitMode {
    case page, width

    public func factor(current: CGFloat, row: CGSize, viewport: CGSize) -> CGFloat? {
        guard current.isFinite, current > 0, row.width > 0, row.height > 0,
              viewport.width > 0, viewport.height > 0 else { return nil }
        let width = viewport.width / row.width
        let ratio = self == .width ? width : min(width, viewport.height / row.height)
        let factor = current * ratio
        return factor.isFinite && factor > 0 ? factor : nil
    }
}

extension PDFView {
    @MainActor
    public func applyReaderPageLayout(_ mode: PDFDisplayMode) {
        let page = currentPage
        #if os(iOS)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let usesPager = mode == .singlePage && !isPad
        if !usesPager && isUsingPageViewController {
            usePageViewController(false)
        }
        if isPad {
            displaysPageBreaks = mode != .singlePage
        }
        displayMode = mode
        displayDirection = usesPager ? .horizontal : .vertical
        if usesPager && !isUsingPageViewController {
            usePageViewController(true)
        }
        if page != nil { layoutIfNeeded() }
        #else
        displayDirection = .vertical
        displayMode = mode
        #endif
        if let page { go(to: page) }
    }
}

extension PDFDisplayMode {
    public var readerIsContinuous: Bool { self == .singlePageContinuous || self == .twoUpContinuous }
    public var readerShowsSpread: Bool { self == .twoUp || self == .twoUpContinuous }
}

public struct ReaderPDFPageStops {
    public init(pageCount: Int, spread: Bool, cover: Bool) {
        self.pageCount = pageCount
        self.spread = spread
        self.cover = cover
    }

    public let pageCount: Int
    public let spread: Bool
    public let cover: Bool

    private var firstRowCount: Int { spread && !cover ? 2 : 1 }
    private var rowSize: Int { spread ? 2 : 1 }

    public var count: Int {
        guard pageCount > 0 else { return 0 }
        return 1 + (max(0, pageCount - firstRowCount) + rowSize - 1) / rowSize
    }

    public func pages(containing page: Int) -> ClosedRange<Int>? {
        guard (0..<pageCount).contains(page) else { return nil }
        return pages(atStop: stop(for: page))
    }

    public func fraction(for page: Int) -> Double {
        Double(stop(for: page)) / Double(max(1, count - 1))
    }

    public func pages(at fraction: Double) -> ClosedRange<Int>? {
        guard count > 0, fraction.isFinite else { return nil }
        let index = Int((min(1, max(0, fraction)) * Double(count - 1)).rounded())
        return pages(atStop: index)
    }

    public func nextPage(from page: Int, forward: Bool) -> Int? {
        let target = stop(for: page) + (forward ? 1 : -1)
        guard (0..<count).contains(target) else { return nil }
        return pages(atStop: target).lowerBound
    }

    private func stop(for page: Int) -> Int {
        page < firstRowCount ? 0 : 1 + (page - firstRowCount) / rowSize
    }

    private func pages(atStop stop: Int) -> ClosedRange<Int> {
        let first = stop == 0 ? 0 : firstRowCount + (stop - 1) * rowSize
        let size = stop == 0 ? firstRowCount : rowSize
        return first...min(first + size - 1, pageCount - 1)
    }
}

public struct ReaderPDFScrollAxis {
    public init(start: CGFloat, end: CGFloat, viewport: CGFloat) {
        self.start = start
        self.end = end
        self.viewport = viewport
    }

    public let start: CGFloat
    public let end: CGFloat
    public let viewport: CGFloat

    public var hasTravel: Bool { start.isFinite && end.isFinite && abs(end - start) > 0.5 }
    public var visibleFraction: Double {
        guard hasTravel, viewport.isFinite, viewport > 0 else { return 1 }
        return Double(viewport / (viewport + abs(end - start)))
    }

    public func position(from offset: CGFloat) -> Double {
        guard hasTravel, offset.isFinite else { return 0 }
        return min(1, max(0, Double((offset - start) / (end - start))))
    }

    public func isAtEnd(_ offset: CGFloat) -> Bool {
        guard hasTravel, offset.isFinite else { return false }
        let remaining = end > start ? end - offset : offset - end
        return remaining <= 1
    }

    // Use the same physical pixels when landing and when PDFKit lays the page out again.
    public func constrainedPixel(_ offset: CGFloat, scale: CGFloat) -> CGFloat {
        let clamped = min(max(start, end), max(min(start, end), offset))
        return (clamped * scale).rounded() / scale
    }

    public func offset(at position: Double) -> CGFloat? {
        guard hasTravel, position.isFinite else { return nil }
        return start + (end - start) * CGFloat(min(1, max(0, position)))
    }
}

public struct ReaderPDFScrollMetrics: Equatable {
    public init(fraction: Double, visibleFraction: Double) {
        self.fraction = fraction
        self.visibleFraction = visibleFraction
    }

    public let fraction: Double
    public let visibleFraction: Double
}

public struct ReaderPDFPageTurnViewport {
    public init(scale: CGFloat, horizontalFraction: Double, verticalFraction: Double) {
        self.scale = scale
        self.horizontalFraction = horizontalFraction
        self.verticalFraction = verticalFraction
    }

    public let scale: CGFloat
    public let horizontalFraction: Double
    public let verticalFraction: Double
}

public enum ReaderPDFPanDirection: Equatable {
    case left, right, up, down

    public init(movement: CGPoint) {
        // Dragging the paper to the left or up moves the viewport forward.
        if abs(movement.x) > abs(movement.y) {
            self = movement.x < 0 ? .right : .left
        } else {
            self = movement.y < 0 ? .down : .up
        }
    }

    public var isHorizontal: Bool { self == .left || self == .right }
    public var advances: Bool { self == .right || self == .down }

    public func distance(in movement: CGPoint) -> CGFloat {
        let translation = isHorizontal ? movement.x : movement.y
        return advances ? -translation : translation
    }
}

public struct ReaderPDFPositionTrack {
    public let height: CGFloat
    public let thumb: CGFloat

    public init(height: CGFloat, visibleFraction: Double?) {
        self.height = max(0, height)
        thumb = min(self.height, max(28, self.height * CGFloat(visibleFraction ?? 0)))
    }

    public func top(at fraction: Double) -> CGFloat {
        (height - thumb) * CGFloat(min(1, max(0, fraction)))
    }

    public func grab(at y: CGFloat, fraction: Double) -> CGFloat {
        let offset = y - top(at: fraction)
        return (0...thumb).contains(offset) ? offset : thumb / 2
    }

    public func fraction(at y: CGFloat, grabOffset: CGFloat) -> Double {
        guard height > thumb else { return 0 }
        return Double(min(1, max(0, (y - grabOffset) / (height - thumb))))
    }
}
