/// Zero-based physical page groups shared by both reader front ends.
public struct PDFPageStops {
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

    public func pages(inRow row: Int) -> ClosedRange<Int>? {
        guard (0..<count).contains(row) else { return nil }
        return pages(atStop: row)
    }

    public func stop(for page: Int) -> Int {
        page < firstRowCount ? 0 : 1 + (page - firstRowCount) / rowSize
    }

    private func pages(atStop stop: Int) -> ClosedRange<Int> {
        let first = stop == 0 ? 0 : firstRowCount + (stop - 1) * rowSize
        let size = stop == 0 ? firstRowCount : rowSize
        return first...min(first + size - 1, pageCount - 1)
    }
}
