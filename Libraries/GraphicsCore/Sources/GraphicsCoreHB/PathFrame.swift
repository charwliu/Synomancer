import GraphicsCore

/// Path coordinates are in the same y-down user space as the returned line origins.
public struct HBTextPath: Sendable {
    let measure: PathMeasure
    let rule: FillRule
    public var bounds: Rect2D { measure.bounds }

    public init(_ path: [PathElement2D], rule: FillRule = .evenOdd, tolerance: Double = 0.1) throws {
        measure = try PathMeasure(path, tolerance: tolerance)
        self.rule = rule
        guard bounds.size.width > 0, bounds.size.height > 0 else { throw FontError.invalidRun }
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
            intervals = try path.measure.interiorIntervals(across: start..<(start + height),
                                                          vertical: vertical, rule: path.rule)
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
