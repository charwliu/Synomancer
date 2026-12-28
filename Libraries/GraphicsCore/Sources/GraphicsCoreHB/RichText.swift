import GraphicsCore

/// Dimensions in layout points. The host draws the object at the returned fragment bounds.
public struct HBAttachment: Sendable {
    public let id: String
    public let advance, ascent, descent: Double

    public init(id: String, advance: Double, ascent: Double, descent: Double) throws {
        guard [advance, ascent, descent].allSatisfy({ $0.isFinite && $0 >= 0 }),
              (ascent + descent).isFinite else { throw FontError.invalidRun }
        self.id = id
        self.advance = advance
        self.ascent = ascent
        self.descent = descent
    }
}

/// Baseline-relative extents of the paragraph font, even on lines containing only smaller runs.
public struct HBLineStrut: Hashable, Sendable {
    public let ascent, descent: Double

    public init(ascent: Double, descent: Double) {
        self.ascent = ascent
        self.descent = descent
    }
}

public struct HBParagraphStyle: Sendable {
    public var lineStrut: HBLineStrut?
    public var direction: HBDirection = .natural
    public var alignment: HBAlignment = .start
    /// Nil follows alignment, except justified paragraphs end at their natural leading edge.
    public var lastLineAlignment: HBAlignment?

    func alignment(final: Bool) -> HBAlignment {
        guard final else { return alignment }
        return lastLineAlignment ?? (alignment == .justified ? .natural : alignment)
    }
    /// Insets from the logical leading/trailing edges. A nil first indent inherits headIndent.
    public var firstLineHeadIndent: Double?
    public var headIndent = 0.0
    public var tailIndent = 0.0
    public var spacingBefore = 0.0
    public var spacingAfter = 0.0
    public var lineSpacing = 0.0
    public var minimumLineHeight = 0.0
    public var lineHeightMultiple = 1.0
    public var tabStops: [Double] = []
    public var defaultTabInterval = 36.0
    public var hyphenation: HBHyphenation = .manual
    public var allowsWrapping = true
    public var breakSpaces = false
    public var wrapByCharacter = false

    public init() {}

    func validate(extent: Double) throws {
        if let strut = lineStrut {
            let height = strut.ascent + strut.descent
            guard height.isFinite, height >= 0 else { throw FontError.invalidRun }
        }
        let first = firstLineHeadIndent ?? headIndent
        guard [first, headIndent, tailIndent, spacingBefore, spacingAfter, lineSpacing,
               minimumLineHeight].allSatisfy({ $0.isFinite && $0 >= 0 }),
              max(first, headIndent) + tailIndent < extent,
              lineHeightMultiple.isFinite, lineHeightMultiple > 0,
              defaultTabInterval.isFinite, defaultTabInterval > 0,
              zip([0] + tabStops, tabStops).allSatisfy({ $0 < $1 && $1.isFinite })
        else { throw FontError.invalidRun }
    }

    func tabAdvance(at position: Double) -> Double {
        if let next = tabStops.first(where: { $0 > position }) { return next - position }
        return defaultTabInterval - (position - (tabStops.last ?? 0))
            .truncatingRemainder(dividingBy: defaultTabInterval)
    }
}

/// Inline line boxes with half-leading on each side of the font metrics.
public enum HBLineHeight: Hashable, Sendable {
    case normal
    case points(Double)
}

public struct HBTextStyle: Sendable {
    /// Nil keeps the native line metrics used by non-CSS clients.
    public var lineHeight: HBLineHeight?
    public var font: FontRequest
    /// Extra advance per shaped cluster in points. Positive baseline offsets raise horizontal text.
    public var tracking = 0.0
    public var baselineOffset = 0.0
    public var foreground, background, underlineColor: ColorValue?
    public var underline = false
    public var strikethrough = false
    public var link: String?
    /// Override repeating tab stops for this run. Zero suppresses tab advance.
    public var tabInterval: Double?
    /// Applied at paragraph starts only.
    public var paragraph: HBParagraphStyle?
    /// An attachment span must cover a single U+FFFC object replacement character.
    public var attachment: HBAttachment?
    public var ruby: HBRuby?

    public init(font: FontRequest) { self.font = font }
}

public struct HBSpan: Sendable {
    public let range: TextRange
    public let style: HBTextStyle

    public init(range: TextRange, style: HBTextStyle) {
        self.range = range
        self.style = style
    }
}

/// Visual order, baseline-local bounds. Tabs and attachments have no glyph run.
public struct HBFragment: Sendable {
    public let range: TextRange
    public let style: HBTextStyle
    public let runIndex: Int?
    public let bounds: Rect2D
    public let underlineBounds, strikethroughBounds: Rect2D?
    let caretRange: Range<Int>
}

struct ComposedLine {
    let blob: TextBlob
    let fragments: [HBFragment]
    var advance: Double
    var supplements: [HBSupplement] = []
}

/// Contiguous, sorted UTF-16 spans. Resolve overrides once before line fitting.
struct StyledInput {
    let spans: [HBSpan]
    let base: HBTextStyle

    init(_ input: TextRange, base: HBTextStyle, overrides: [HBSpan]) throws {
        let source = input.source
        let bounds = try source.convert(input, to: .utf16).bounds
        func validate(_ style: HBTextStyle) throws {
            if case .points(let height) = style.lineHeight, !height.isFinite || height < 0 {
                throw FontError.invalidRun
            }
            guard style.font.orientation == base.font.orientation,
                  style.tabInterval.map({ $0.isFinite && $0 >= 0 }) ?? true,
                  style.tracking.isFinite, style.baselineOffset.isFinite else { throw FontError.invalidRun }
        }
        try validate(base)
        guard base.attachment == nil, base.ruby == nil else { throw FontError.invalidRun }
        let sorted = try overrides.map {
            HBSpan(range: try source.convert($0.range, to: .utf16), style: $0.style)
        }.sorted { $0.range.bounds.lowerBound < $1.range.bounds.lowerBound }
        var result: [HBSpan] = []
        var cursor = bounds.lowerBound
        func fill(to end: Int) throws {
            if cursor < end {
                result.append(HBSpan(range: try source.range(cursor..<end, in: .utf16), style: base))
            }
        }
        for span in sorted {
            try validate(span.style)
            let r = span.range.bounds
            guard !r.isEmpty, cursor <= r.lowerBound, r.upperBound <= bounds.upperBound else {
                throw TextIndexError.invalidMapping
            }
            for offset in [r.lowerBound, r.upperBound] {
                let point = try source.range(offset..<offset, in: .utf16)
                guard try source.caret(at: point, affinity: .downstream) == point else {
                    throw TextIndexError.splitGrapheme
                }
            }
            if span.style.attachment != nil, try span.range.substring() != "\u{fffc}" {
                throw FontError.invalidRun
            }
            if let ruby = span.style.ruby {
                let baseText = try span.range.substring()
                guard ruby.font.orientation == base.font.orientation, span.style.attachment == nil,
                      !baseText.contains(where: { $0.isNewline || $0 == "\t" }) else {
                    throw FontError.invalidRun
                }
            }
            try fill(to: r.lowerBound)
            result.append(span)
            cursor = r.upperBound
        }
        try fill(to: bounds.upperBound)
        spans = result
        self.base = base
    }

    func starting(at offset: Int) -> ArraySlice<HBSpan> {
        var low = 0, high = spans.count
        while low < high {
            let mid = (low + high) / 2
            if spans[mid].range.bounds.upperBound <= offset { low = mid + 1 } else { high = mid }
        }
        return spans[low...]
    }
}
