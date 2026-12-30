import GraphicsCore
import EBookStyles

package extension EBookLayout.TableViewport {
    func localPoint(_ point: Point2D) -> Point2D? {
        contentPoint(point)
    }

    func localBounds(_ rect: Rect2D) -> Rect2D {
        contentRect(rect)
    }
}

package extension EBookLayout.Page {
    var artworkSize: Size2D { size }
    var illustrationRegion: Rect2D { illustrationBounds }
    var continuationRegion: Rect2D? { continuation?.frame }
    var spreadRegions: [Rect2D] {
        var regions = floatingImages.map { $0.rect }
        regions += spanningImages.map { $0.rect }
        // A single column can host the next chapter below an illustration.
        // Use the same line extents as remainingTableColumns for that column.
        regions += columns.compactMap { column in
            let bounds = column.bounds
            guard let next = continuationRegion, bounds.intersects(next),
                  next.minY > bounds.minY else { return bounds }
            guard let bottom = column.lines.map(\.bounds.maxY).max() else { return nil }
            return Rect2D(x: bounds.minX, y: bounds.minY, width: bounds.width,
                          height: bottom - bounds.minY)
        }
        regions += inlineTables.map { $0.frame }
        if let table { regions.append(table.frame) }
        return regions
    }
}

package extension EBookLayout.TablePage {
    var contentBounds: Rect2D {
        Rect2D(origin: frame.origin, size: Size2D(width: fragment.width, height: fragment.height))
    }
}

package extension EBookLayout {
    func continuousRegion(onPage index: Int) -> Rect2D {
        continuousFrame(onPage: index, mode: writingMode)
    }

    func selectionBoxes(for range: Range<Int>, onPage index: Int) -> [Rect2D] {
        selectionRects(for: range, onPage: index).map { $0 }
    }

    func hasTableSelection(_ range: Range<Int>, onPage index: Int) -> Bool {
        !tableSelectionRects(for: range, onPage: index).isEmpty
    }
}
