import GraphicsCore

/// Path coordinates are in the same y-down user space as the returned line origins.
public struct HBTextPath: Sendable {
    let measure: PathMeasure
    let rule: FillRule
    private var exclusions: [Rect2D] = []
    public var bounds: Rect2D { measure.bounds }

    public init(_ path: [PathElement2D], rule: FillRule = .evenOdd, tolerance: Double = 0.1) throws {
        measure = try PathMeasure(path, tolerance: tolerance)
        self.rule = rule
        guard bounds.size.width > 0, bounds.size.height > 0 else { throw FontError.invalidRun }
    }

    /// Remove the union of rectangular obstacles from each line band. An
    /// even-odd path alone would reopen the overlap of two floating images.
    public init(rect: Rect2D, excluding obstacles: [Rect2D]) throws {
        let x = rect.origin.x, y = rect.origin.y
        let r = x + rect.size.width, b = y + rect.size.height
        guard rect.size.width > 0, rect.size.height > 0 else { throw FontError.invalidRun }
        try self.init([.move(rect.origin), .line(.init(x: r, y: y)), .line(.init(x: r, y: b)),
                       .line(.init(x: x, y: b)), .close])
        for obstacle in obstacles {
            let a = obstacle.origin, size = obstacle.size
            guard a.x.isFinite, a.y.isFinite, (a.x + size.width).isFinite, (a.y + size.height).isFinite
            else { throw FontError.invalidRun }
            if size.width > 0, size.height > 0, a.x < r, a.y < b, a.x + size.width > x, a.y + size.height > y {
                exclusions.append(obstacle)
            }
        }
    }

    func slots(across band: Range<Double>, vertical: Bool) throws -> [Range<Double>] {
        guard !exclusions.isEmpty else {
            return try measure.interiorIntervals(across: band, vertical: vertical, rule: rule)
        }
        var blocked = [Range<Double>]()
        for rect in exclusions {
            let p = rect.origin, s = rect.size
            let start = vertical ? p.x : p.y
            let end = start + (vertical ? s.width : s.height)
            if start < band.upperBound && end > band.lowerBound {
                blocked.append(vertical ? p.y..<(p.y + s.height) : p.x..<(p.x + s.width))
            }
        }
        var cursor = vertical ? bounds.origin.y : bounds.origin.x
        let limit = cursor + (vertical ? bounds.size.height : bounds.size.width)
        var result = [Range<Double>]()
        for obstacle in blocked.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if obstacle.lowerBound > cursor { result.append(cursor..<min(limit, obstacle.lowerBound)) }
            cursor = max(cursor, obstacle.upperBound)
            if cursor >= limit { return result }
        }
        if cursor < limit { result.append(cursor..<limit) }
        return result
    }
}

extension HBFonts {
    /// Continue with the same input and the previous visibleRange upper bound.
    /// Keeping the complete paragraph preserves bidi context across frames.
    public func frame(_ input: TextRange, defaultStyle: HBTextStyle, spans: [HBSpan] = [],
                      path: HBTextPath, startingAt offset: Int? = nil,
                      paragraph: HBParagraphStyle = .init()) throws -> HBFrame {
        let start = offset ?? input.bounds.lowerBound
        guard start >= input.bounds.lowerBound, start <= input.bounds.upperBound else {
            throw TextIndexError.outOfBounds
        }
        let point = try input.source.range(start..<start, in: input.unit)
        let resume = try input.source.convert(point, to: .utf16).bounds.lowerBound
        let flow = PathFlow(path, orientation: defaultStyle.font.orientation)
        let lines = try typeset(input, defaultStyle: defaultStyle, spans: spans, extent: flow.extent,
                                paragraph: paragraph, flow: flow, resume: resume)
        let end = lines.last?.consumed.bounds.upperBound ?? start
        return try HBFrame(bounds: path.bounds, lines: lines, visibleRange: input.source.range(start..<end, in: input.unit),
                           nextLineIndex: lines.count)
    }
}

/// One cursor per layout operation. Additional intervals of the same band are
/// available until a paragraph ends or a taller line needs a new band.
final class PathFlow {
    enum Stop: Error { case full }
    let extent: Double
    private let path: HBTextPath
    private let vertical, reverse: Bool
    private let limit, origin: Double
    private var intervals: [Range<Double>] = []
    private var floor = 0.0
    private var used = false
    private var trials = 0
    private(set) var height = 0.0
    private(set) var slot = 0.0..<0.0

    init(_ path: HBTextPath, orientation: WritingOrientation) {
        self.path = path
        vertical = orientation != .horizontal
        reverse = orientation == .verticalRightToLeft
        let box = path.bounds
        extent = vertical ? box.size.height : box.size.width
        limit = vertical ? box.size.width : box.size.height
        origin = vertical ? box.origin.x + (reverse ? box.size.width : 0) : box.origin.y
    }

    func prepare(cross: inout Double, minimum: Double, rtl: Bool, inset: Double, spacing: Double) throws {
        while true {
            try Task.checkCancellation()
            trials += 1
            guard trials <= 100_000 else { throw FontError.limitExceeded }
            if let candidate = intervals.popLast() {
                if candidate.upperBound - candidate.lowerBound <= inset {
                    if intervals.isEmpty { cross += used ? height + spacing : max(1, height / 4) }
                    continue
                }
                slot = candidate
                return
            }
            height = max(minimum, floor)
            guard height > 0, cross + height <= limit, cross + height > cross else { throw Stop.full }
            let start = reverse ? origin - cross - height : origin + cross
            intervals = try path.slots(across: start..<(start + height), vertical: vertical)
            if !rtl { intervals.reverse() }
            used = false
            if intervals.allSatisfy({ $0.upperBound - $0.lowerBound <= inset }) {
                intervals.removeAll()
                cross += max(1, height / 4)
            }
        }
    }

    func accept(width: Double, available: Double, required: Double, cross: inout Double,
                spacing: Double) -> Bool {
        if required > height {
            floor = required
            intervals.removeAll()
            if used { cross += height + spacing }
            return false
        }
        if width > available {
            if intervals.isEmpty { cross += used ? height + spacing : max(1, height / 4) }
            return false
        }
        return true
    }

    func finish(cross: inout Double, final: Bool, spacing: Double) {
        floor = 0
        used = true
        if final { intervals.removeAll() }
        if intervals.isEmpty { cross += height + spacing }
    }

    func baseline(_ local: Double) -> Double { origin + local }
}
