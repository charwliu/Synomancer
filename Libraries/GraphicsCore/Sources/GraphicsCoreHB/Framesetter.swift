import GraphicsCore

/// Reuse fitted lines across rectangular pages with the same inline extent.
/// Page boundaries preserve the original paragraph direction, indents and justification.
public struct HBFramesetter: Sendable {
    public let lines: [HBLine]
    public let extent: Double
    private let input: TextRange
    private let orientation: WritingOrientation

    public init(fonts: HBFonts, input: TextRange, defaultStyle: HBTextStyle,
                spans: [HBSpan], extent: Double, paragraph: HBParagraphStyle = .init()) throws {
        self.input = input
        self.extent = extent
        orientation = defaultStyle.font.orientation
        lines = try fonts.layout(input, defaultStyle: defaultStyle, spans: spans, extent: extent, paragraph: paragraph)
    }

    /// Capacity is the height of a horizontal frame or the width of a vertical frame.
    /// Returns an empty frame if even the first line cannot fit.
    public func frame(startingAt first: Int = 0, capacity: Double,
                      origin: Point2D = Point2D(x: 0, y: 0)) throws -> HBFrame {
        guard (0...lines.count).contains(first) else { throw TextIndexError.outOfBounds }
        let vertical = orientation != .horizontal
        let reverse = orientation == .verticalRightToLeft
        let size = Size2D(width: vertical ? capacity : extent, height: vertical ? extent : capacity)
        guard capacity.isFinite, capacity > 0, (origin.x + size.width).isFinite,
              (origin.y + size.height).isFinite else { throw FontError.invalidRun }
        let start = first < lines.count ? lines[first].blockRange.lowerBound : 0
        let lo = first < lines.count ? lines[first].consumed.bounds.lowerBound : input.bounds.upperBound
        var placed: [HBLine] = []
        for var line in lines[first...] {
            guard line.blockRange.upperBound - start <= capacity else { break }
            let x = origin.x + line.origin.x + (vertical ? (reverse ? capacity + start : -start) : 0)
            let y = origin.y + line.origin.y - (vertical ? 0 : start)
            guard x.isFinite, y.isFinite else { throw FontError.invalidRun }
            line.origin = Point2D(x: x, y: y)
            placed.append(line)
        }
        let hi = placed.last?.consumed.bounds.upperBound ?? lo
        return try HBFrame(bounds: Rect2D(origin: origin, size: size), lines: placed,
                                 visibleRange: input.source.range(lo..<hi, in: input.unit),
                                 nextLineIndex: first + placed.count)
    }
}

/// Frame queries use the same coordinate system as the supplied frame origin.
public struct HBFrame: Sendable {
    public let bounds: Rect2D
    public let lines: [HBLine]
    public let visibleRange: TextRange
    public let nextLineIndex: Int

    public func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit? {
        var best: (Double, TextHit)?
        for line in lines.reversed() {
            let local = Point2D(x: point.x - line.origin.x, y: point.y - line.origin.y)
            guard let hit = try line.hitTest(local, nearest: nearest) else { continue }
            let caret = hit.caret.translated(by: line.origin)
            let dx = point.x - caret.position.x, dy = point.y - caret.position.y
            let distance = dx * dx + dy * dy
            let translated = try TextHit(caret: caret, sources: hit.sources, inside: hit.inside)
            if hit.inside { return translated }
            if distance < (best?.0 ?? .infinity) { best = (distance, translated) }
        }
        return best?.1
    }

    public func carets(at point: TextRange) throws -> [TextCaret] {
        let query = try visibleRange.source.convert(point, to: visibleRange.unit)
        guard query.bounds.isEmpty else { throw TextIndexError.invalidMapping }
        return try lines.flatMap { line in
            try line.carets(at: query).map { $0.translated(by: line.origin) }
        }
    }

    public func selection(_ range: TextRange) throws -> [TextSelectionGeometry] {
        let query = try visibleRange.source.convert(range, to: visibleRange.unit)
        return try lines.flatMap { line in
            try line.selection(query).map { selection in
                try TextSelectionGeometry(range: selection.range, contours: selection.contours.map { contour in
                    contour.map { Point2D(x: $0.x + line.origin.x, y: $0.y + line.origin.y) }
                })
            }
        }
    }
}

private extension TextCaret {
    func translated(by origin: Point2D) -> TextCaret {
        TextCaret(point: point, affinity: affinity,
                  position: Point2D(x: position.x + origin.x, y: position.y + origin.y))
    }
}
