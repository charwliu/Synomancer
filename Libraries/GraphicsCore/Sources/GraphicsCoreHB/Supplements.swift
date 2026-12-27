import GraphicsCore

public struct HBRuby: Sendable {
    public enum Position: Sendable { case before, after }
    public enum Alignment: Sendable { case start, center, end }
    public let text: String
    public let font: FontRequest
    public let position: Position
    public let alignment: Alignment
    public let gap: Double

    public init(_ text: String, font: FontRequest, position: Position = .before,
                alignment: Alignment = .center, gap: Double = 0) throws {
        guard !text.isEmpty, !text.contains(where: { $0.isNewline || $0 == "\t" }),
              gap.isFinite, gap >= 0 else { throw FontError.invalidRun }
        self.text = text
        self.font = font
        self.position = position
        self.alignment = alignment
        self.gap = gap
    }

    func offset(_ excess: Double) -> Double {
        switch alignment {
        case .start: 0
        case .center: excess / 2
        case .end: excess
        }
    }
}

/// Draw the separate blob at this baseline-local origin. Its own mapping uses
/// the annotation text; source always belongs to the original document.
public struct HBSupplement: Sendable {
    public enum Kind: Sendable { case ruby, hyphen }
    public let kind: Kind
    public let source: TextRange
    public let blob: TextBlob
    public let origin: Point2D
    public let bounds: Rect2D
}

struct HBInsets {
    var before = 0.0
    var after = 0.0
}

struct Mark {
    let blob: TextBlob
    let width, ascent, descent: Double
    let vertical: Bool

    init(_ text: String, font: FontRequest, fonts: HBFonts) throws {
        let input = try TextIndexMap(text).range(0..<text.utf16.count, in: .utf16)
        let blob = try fonts.shape(input, request: font)
        let upright = font.orientation != .horizontal
        var width = 0.0, ascent = 0.0, descent = 0.0
        for run in blob.runs {
            let metrics = try blob.fonts.face(run.font).metrics
            ascent = max(ascent, upright ? font.size / 2 : metrics.ascent * font.size)
            descent = max(descent, upright ? font.size / 2 : metrics.descent * font.size)
            for glyph in run.glyphs { width += upright ? glyph.advance.y : glyph.advance.x }
        }
        self.blob = blob
        self.width = width
        self.ascent = ascent
        self.descent = descent
        vertical = upright
    }

    func place(_ kind: HBSupplement.Kind, source: TextRange, along: Double, baseline: Double) throws -> HBSupplement {
        func point(_ a: Double, _ b: Double) -> Point2D {
            vertical ? Point2D(x: b, y: a) : Point2D(x: a, y: b)
        }
        let height = ascent + descent
        guard (along + width).isFinite, (baseline - ascent).isFinite, (baseline + descent).isFinite,
              height.isFinite else { throw FontError.invalidRun }
        let size = Size2D(width: vertical ? height : width, height: vertical ? width : height)
        return HBSupplement(kind: kind, source: source, blob: blob, origin: point(along, baseline),
                            bounds: Rect2D(origin: point(along, baseline - ascent), size: size))
    }
}

struct RubyGroup {
    let source: TextRange
    let ruby: HBRuby
    let mark: Mark

    func reserve(in line: ComposedLine, insets: inout [Int: HBInsets]) throws {
        let indices = line.fragments.indices.filter { line.fragments[$0].range.bounds.overlaps(source.bounds) }
        guard let first = indices.first, let last = indices.last, last - first + 1 == indices.count
        else { throw FontError.invalidRun }
        let width = indices.reduce(0.0) { sum, index in
            let size = line.fragments[index].bounds.size
            return sum + (mark.vertical ? size.height : size.width)
        }
        let extra = mark.width - width
        if extra > 0 {
            let before = ruby.offset(extra)
            insets[line.fragments[first].range.bounds.lowerBound, default: HBInsets()].before = before
            insets[line.fragments[last].range.bounds.lowerBound, default: HBInsets()].after = extra - before
        }
    }

    func place(in line: ComposedLine) throws -> HBSupplement {
        var lo = Double.infinity, hi = -Double.infinity, top = lo, bottom = hi
        for item in line.fragments where item.range.bounds.overlaps(source.bounds) {
            let rect = item.bounds
            let a = mark.vertical ? rect.origin.y : rect.origin.x
            let b = mark.vertical ? rect.origin.x : rect.origin.y
            lo = min(lo, a)
            hi = max(hi, a + (mark.vertical ? rect.size.height : rect.size.width))
            top = min(top, b)
            bottom = max(bottom, b + (mark.vertical ? rect.size.width : rect.size.height))
        }
        // In right-to-left columns the preceding side is the right side.
        let lowSide = (ruby.position == .before) != (ruby.font.orientation == .verticalRightToLeft)
        let baseline = lowSide ? top - ruby.gap - mark.descent : bottom + ruby.gap + mark.ascent
        return try mark.place(.ruby, source: source, along: lo + ruby.offset(hi - lo - mark.width), baseline: baseline)
    }
}
