import CoreGraphics
import GraphicsCore
import EBookStyles

package extension CGPoint {
    var pagePoint: Point2D { .init(x: x, y: y) }
}

package extension CGSize {
    var pageSize: Size2D { .init(width: width, height: height) }
}

package extension CGRect {
    var pageRect: Rect2D {
        if isNull { return .init(origin: .init(x: 0, y: 0), size: .init(width: 0, height: 0)) }
        return .init(origin: origin.pagePoint, size: size.pageSize)
    }
}

package extension EBookLayout.TableViewport {
    func localPoint(_ point: Point2D) -> Point2D? {
        contentPoint(CGPoint(x: point.x, y: point.y))?.pagePoint
    }

    func localBounds(_ rect: Rect2D) -> Rect2D {
        contentRect(CGRect(x: rect.origin.x, y: rect.origin.y, width: rect.size.width, height: rect.size.height)).pageRect
    }
}

package extension EBookLayout.Page {
    var artworkSize: Size2D { size.pageSize }
    var illustrationRegion: Rect2D { illustrationBounds.pageRect }
    var continuationRegion: Rect2D? { continuation?.frame.pageRect }
    var spreadRegions: [Rect2D] {
        var regions = floatingImages.map { $0.rect.pageRect }
        regions += spanningImages.map { $0.rect.pageRect }
        regions += columns.map { $0.bounds.pageRect }
        regions += inlineTables.map { $0.frame.pageRect }
        if let table { regions.append(table.frame.pageRect) }
        return regions
    }
}

package extension EBookLayout.TablePage {
    var contentBounds: Rect2D {
        Rect2D(origin: frame.origin.pagePoint, size: Size2D(width: fragment.width, height: fragment.height))
    }
}

package extension EBookLayout {
    func continuousRegion(onPage index: Int) -> Rect2D {
        continuousFrame(onPage: index, mode: writingMode).pageRect
    }

    func selectionBoxes(for range: Range<Int>, onPage index: Int) -> [Rect2D] {
        selectionRects(for: range, onPage: index).map { $0.pageRect }
    }

    func hasTableSelection(_ range: Range<Int>, onPage index: Int) -> Bool {
        !tableSelectionRects(for: range, onPage: index).isEmpty
    }
}
