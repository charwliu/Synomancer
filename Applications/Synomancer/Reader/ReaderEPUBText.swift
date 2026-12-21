import Foundation

/// A point in a character-data chunk, counted in UTF-16 per EPUB CFI.
/// https://idpf.org/epub/linking/cfi/epub-cfi-20170105.html
struct ReaderEPUBPoint: Equatable, Sendable {
    let path: [Int]
    let offset: Int
}

enum ReaderEPUBAffinity: Equatable, Sendable {
    case before, after
}

struct ReaderEPUBText: Sendable {
    struct Source: Sendable {
        let path: [Int]
        var range: Range<Int>
    }

    struct Span: Sendable {
        var logical: Range<Int>
        var sources: [Source]
        let linear: Bool
        var atomic = false
    }

    /// An authored run of collapsible whitespace, including runs discarded by text extraction.
    struct InlineWhitespace: Sendable {
        let offset: Int
        let path: [Int]
    }

    let string: String
    let length: Int
    let paragraphs: [Range<Int>]
    let paragraphSeparators: Set<Int>
    let collapsedSpaces: Set<Int>
    private let inlineWhitespace: [InlineWhitespace]
    private let spans: [Span]
    private let byPath: [[Int]: [Int]]

    func whitespace(at offsets: ClosedRange<Int>, afterBox previous: [Int]?, beforeBox next: [Int]?) -> Int? {
        // The source may have collapsed several runs at one logical offset. A CFI path identifies
        // which of those runs belongs to this gap in the independently laid out inline flow.
        var lower = 0
        var upper = inlineWhitespace.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if inlineWhitespace[middle].offset < offsets.lowerBound { lower = middle + 1 }
            else { upper = middle }
        }
        for run in inlineWhitespace[lower...] {
            if run.offset > offsets.upperBound { break }
            if let previous, !previous.lexicographicallyPrecedes(run.path) || run.path.starts(with: previous) { continue }
            if let next, !run.path.lexicographicallyPrecedes(next) { continue }
            return run.offset
        }
        return nil
    }

    func plainTextRuns() -> [(path: [Int], range: Range<Int>)] {
        var runs: [(path: [Int], range: Range<Int>)] = []
        for span in spans where !span.atomic {
            guard let path = span.sources.first?.path, span.sources.allSatisfy({ $0.path == path }) else { continue }
            if let last = runs.indices.last, runs[last].path == path, runs[last].range.upperBound == span.logical.lowerBound {
                runs[last].range = runs[last].range.lowerBound..<span.logical.upperBound
            } else {
                runs.append((path, span.logical))
            }
        }
        return runs
    }

    fileprivate init(string: String, length: Int, paragraphs: [Range<Int>], paragraphSeparators: Set<Int>,
                     collapsedSpaces: Set<Int>, inlineWhitespace: [InlineWhitespace], spans: [Span]) {
        self.string = string
        self.length = length
        self.paragraphs = paragraphs
        self.paragraphSeparators = paragraphSeparators
        self.collapsedSpaces = collapsedSpaces
        self.inlineWhitespace = inlineWhitespace
        self.spans = spans
        var index: [[Int]: [Int]] = [:]
        for (position, span) in spans.enumerated() {
            for source in span.sources where index[source.path]?.last != position {
                index[source.path, default: []].append(position)
            }
        }
        self.byPath = index
    }

    func isScalarBoundary(_ offset: Int) -> Bool {
        guard (0...length).contains(offset) else { return false }
        return offset == length || !(0xdc00...0xdfff).contains((string as NSString).character(at: offset))
    }

    func translationText(in range: Range<Int>) -> String {
        guard !range.isEmpty, isScalarBoundary(range.lowerBound), isScalarBoundary(range.upperBound) else { return "" }
        return ReaderTranslationText.text(string, paragraphs: paragraphs(in: range))
    }

    // Paragraphs are ordered and disjoint. Skip the chapter prefix without
    // copying it, including when the offset falls between two paragraphs.
    func paragraphs(endingAfter offset: Int) -> ArraySlice<Range<Int>> {
        var lower = 0
        var upper = paragraphs.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if paragraphs[middle].upperBound <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return paragraphs[lower...]
    }

    func paragraph(containing offset: Int) -> Range<Int>? {
        guard let first = paragraphs(endingAfter: offset).first, first.contains(offset) else { return nil }
        return first
    }

    func paragraphs(in range: Range<Int>) -> [Range<Int>] {
        paragraphs(endingAfter: range.lowerBound)
            .prefix(while: { $0.lowerBound < range.upperBound })
            .map { $0.clamped(to: range) }
    }

    func sourcePoint(at offset: Int, affinity: ReaderEPUBAffinity) -> ReaderEPUBPoint? {
        guard (0...length).contains(offset), !spans.isEmpty else { return nil }
        var lower = 0
        var upper = spans.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let boundary = spans[middle].logical.upperBound
            if boundary < offset || (boundary == offset && affinity == .after) { lower = middle + 1 }
            else { upper = middle }
        }
        var index = min(lower, spans.count - 1)
        if affinity == .before, index > 0, offset <= spans[index].logical.lowerBound { index -= 1 }
        let span = spans[index]
        let delta = min(max(0, offset - span.logical.lowerBound), span.logical.count)
        if span.linear, let source = span.sources.first {
            return ReaderEPUBPoint(path: source.path, offset: source.range.lowerBound + delta)
        }
        if delta == 0, let source = span.sources.first {
            return ReaderEPUBPoint(path: source.path, offset: source.range.lowerBound)
        }
        return span.sources.last.map { ReaderEPUBPoint(path: $0.path, offset: $0.range.upperBound) }
    }

    func logicalOffset(of point: ReaderEPUBPoint, affinity: ReaderEPUBAffinity) -> Int? {
        guard let indices = byPath[point.path] else { return nil }
        var candidates: [Int] = []
        var atomicBoundaries: [Int] = []
        for index in indices {
            let span = spans[index]
            for (position, source) in span.sources.enumerated() where source.path == point.path &&
                (source.range.lowerBound...source.range.upperBound).contains(point.offset) {
                if span.linear {
                    candidates.append(span.logical.lowerBound + point.offset - source.range.lowerBound)
                } else if position == 0 && point.offset == source.range.lowerBound {
                    candidates.append(span.logical.lowerBound)
                    if span.atomic, affinity == .after { atomicBoundaries.append(span.logical.lowerBound) }
                } else if position == span.sources.count - 1 && point.offset == source.range.upperBound {
                    candidates.append(span.logical.upperBound)
                    if span.atomic, affinity == .before { atomicBoundaries.append(span.logical.upperBound) }
                } else {
                    candidates.append(affinity == .before ? span.logical.upperBound : span.logical.lowerBound)
                }
            }
        }
        if !atomicBoundaries.isEmpty { candidates = atomicBoundaries }
        return affinity == .before ? candidates.max() : candidates.min()
    }
}

struct ReaderEPUBTextBuilder {
    enum Whitespace: Int {
        case normal, noWrap, preformatted, preWrap, breakSpaces, preLine, xmlDefault, xmlPreserve

        var wraps: Bool { self != .preformatted && self != .noWrap }
        var hangsAtLineEnd: Bool { self == .preWrap || self == .xmlPreserve }
        var preservesSpaces: Bool {
            self == .preformatted || self == .preWrap || self == .breakSpaces || self == .xmlPreserve
        }

        static func resolve(css: String?, xml: String?, inherited: Self, fallback: Self? = nil) -> Self {
            switch css?.lowercased() {
            case "pre": return .preformatted
            case "pre-wrap": return .preWrap
            case "break-spaces": return .breakSpaces
            case "pre-line": return .preLine
            case "nowrap": return .noWrap
            case "normal", "initial": return .normal
            case "inherit", "unset": return inherited
            default:
                switch xml {
                case "default": return .xmlDefault
                case "preserve": return .xmlPreserve
                default: return fallback ?? inherited
                }
            }
        }
    }

    private(set) var length = 0
    var tracksInlineWhitespace = false
    private var inlineWhitespace: [ReaderEPUBText.InlineWhitespace] = []
    private var collapsedSpaces: Set<Int> = []
    private var text = ""
    private var spans: [ReaderEPUBText.Span] = []
    private var paragraphs: [Range<Int>] = []
    private var blockBreaks: Set<Int> = []
    private var paragraphStart: Int?
    private var pendingSpace: [ReaderEPUBText.Source] = []
    private var mayAddSpace = false
    private var pendingFlowLine = false

    mutating func append(_ value: String, at path: [Int], preservingWhitespace: Bool, sourceOffset: Int = 0) throws {
        guard !value.isEmpty else { return }
        if preservingWhitespace {
            emitSpace()
            beginParagraph()
            let count = value.utf16.count
            append(value, count: count, source: .init(path: path, range: sourceOffset..<sourceOffset + count))
            mayAddSpace = true
            return
        }

        // Collapsible whitespace is ASCII, so every split is a Unicode scalar boundary.
        // Byte indices are local to this scan. CFI and layout positions stay in UTF-16.
        var input = value
        try input.withUTF8 { bytes in
            var start = 0
            var offset = sourceOffset
            while start < bytes.count {
                try Task.checkCancellation()
                let whitespace = Self.isCollapsible(bytes[start])
                var end = start + 1
                var checkedAt = start
                while end < bytes.count {
                    if end - checkedAt >= 4096 {
                        try Task.checkCancellation()
                        checkedAt = end
                    }
                    if Self.isCollapsible(bytes[end]) == whitespace {
                        end += 1
                    } else if !whitespace, !tracksInlineWhitespace, bytes[end] == 0x20,
                              end + 1 < bytes.count, !Self.isCollapsible(bytes[end + 1]) {
                        // A single interior space maps one-to-one unless fixed layout tracks it.
                        end += 2
                    } else {
                        break
                    }
                }
                if whitespace {
                    if tracksInlineWhitespace, inlineWhitespace.last?.offset != length || inlineWhitespace.last?.path != path {
                        inlineWhitespace.append(.init(offset: length, path: path))
                    }
                    let next = offset + (end - start)
                    if mayAddSpace { pendingSpace.append(.init(path: path, range: offset..<next)) }
                    offset = next
                } else {
                    emitSpace()
                    beginParagraph()
                    let run = start == 0 && end == bytes.count ? value : String(decoding: bytes[start..<end], as: UTF8.self)
                    let count = run.utf16.count
                    append(run, count: count, source: .init(path: path, range: offset..<offset + count))
                    offset += count
                    mayAddSpace = true
                }
                start = end
            }
        }
    }

    mutating func appendFixedXHTML(_ value: String, at path: [Int], mode: Whitespace) throws {
        if mode == .preLine {
            try appendSegmentBreaks(value, at: path, mode: mode, onSVGPath: false)
        } else {
            try append(value, at: path, preservingWhitespace: mode.preservesSpaces)
        }
    }

    mutating func appendSVG(_ value: String, at path: [Int], mode: Whitespace, onPath: Bool) throws {
        if pendingFlowLine, !value.isEmpty, mode.preservesSpaces || !value.allSatisfy(\.isWhitespace) {
            pendingFlowLine = false
            breakLine()
        }
        if mode == .normal || mode == .noWrap || (onPath && mode == .preLine) {
            try append(value, at: path, preservingWhitespace: false)
            return
        }
        try appendSegmentBreaks(value, at: path, mode: mode, onSVGPath: onPath)
    }

    private mutating func appendSegmentBreaks(_ value: String, at path: [Int], mode: Whitespace,
                                             onSVGPath: Bool) throws {
        // Preserve the original source offsets when a line feed or tab is changed or discarded.
        let input = value as NSString
        let separators = CharacterSet(charactersIn: mode == .xmlPreserve ? "\r\n\u{000C}\t" : "\r\n\u{000C}")
        let preserve = mode.preservesSpaces
        var start = 0
        while start < input.length {
            try Task.checkCancellation()
            let separator = input.rangeOfCharacter(from: separators, range: NSRange(start..<input.length))
            let end = separator.location == NSNotFound ? input.length : separator.location
            if start < end {
                try append(input.substring(with: NSRange(start..<end)), at: path,
                           preservingWhitespace: preserve, sourceOffset: start)
            }
            guard end < input.length else { break }
            let count = input.character(at: end) == 0x0d && end + 1 < input.length
                && input.character(at: end + 1) == 0x0a ? 2 : 1
            if mode != .xmlDefault {
                let space = mode == .xmlPreserve || onSVGPath
                if space { emitSpace() }
                else { pendingSpace.removeAll(keepingCapacity: true) }
                beginParagraph()
                let source = ReaderEPUBText.Source(path: path, range: end..<end + count)
                let character = space ? " " : "\n"
                if count == 1 {
                    append(character, count: 1, source: source)
                } else {
                    spans.append(.init(logical: length..<length + 1, sources: [source], linear: false))
                    text += character
                    length += 1
                }
                mayAddSpace = space
            }
            start = end + count
        }
    }

    mutating func breakLine() {
        pendingSpace.removeAll(keepingCapacity: true)
        beginParagraph()
        text += "\n"
        length += 1
        mayAddSpace = false
    }

    mutating func finishFlowLine() {
        pendingSpace.removeAll(keepingCapacity: true)
        pendingFlowLine = true
    }

    mutating func appendEmptyFlowParagraph() {
        finishParagraph()
        text += "\n"
        length += 1
    }

    /// Gives a rendered non-text element a single selectable source boundary on each side.
    mutating func appendAtomic(_ value: String, from start: ReaderEPUBPoint, to end: ReaderEPUBPoint) -> Range<Int> {
        emitSpace()
        beginParagraph()
        let range = length..<length + value.utf16.count
        let boundaries = [start, end].map { ReaderEPUBText.Source(path: $0.path, range: $0.offset..<$0.offset) }
        spans.append(.init(logical: range, sources: boundaries, linear: false, atomic: true))
        text += value
        length = range.upperBound
        mayAddSpace = true
        return range
    }

    mutating func finishParagraph() {
        pendingSpace.removeAll(keepingCapacity: true)
        pendingFlowLine = false
        mayAddSpace = false
        guard let paragraphStart else { return }
        if paragraphStart < length { paragraphs.append(paragraphStart..<length) }
        self.paragraphStart = nil
    }

    mutating func finish() -> ReaderEPUBText {
        finishParagraph()
        return ReaderEPUBText(string: text, length: length, paragraphs: paragraphs, paragraphSeparators: blockBreaks,
                              collapsedSpaces: collapsedSpaces, inlineWhitespace: inlineWhitespace, spans: spans)
    }

    func contentRange(from start: Int) -> Range<Int> {
        let lower = start < length && blockBreaks.contains(start) ? start + 1 : start
        return lower..<length
    }

    private mutating func beginParagraph() {
        guard paragraphStart == nil else { return }
        if !paragraphs.isEmpty {
            blockBreaks.insert(length)
            text += "\n"
            length += 1
        }
        paragraphStart = length
    }

    private mutating func emitSpace() {
        guard let first = pendingSpace.first else { return }
        if tracksInlineWhitespace { collapsedSpaces.insert(length) }
        if pendingSpace.count == 1, first.range.count == 1 {
            append(" ", count: 1, source: first)
        } else {
            spans.append(.init(logical: length..<length + 1, sources: pendingSpace, linear: false))
            text += " "
            length += 1
        }
        pendingSpace.removeAll(keepingCapacity: true)
    }

    private mutating func append(_ value: String, count: Int, source: ReaderEPUBText.Source) {
        let end = length + count
        if let last = spans.indices.last, spans[last].linear, spans[last].logical.upperBound == length,
           spans[last].sources[0].path == source.path, spans[last].sources[0].range.upperBound == source.range.lowerBound {
            spans[last].logical = spans[last].logical.lowerBound..<end
            spans[last].sources[0].range = spans[last].sources[0].range.lowerBound..<source.range.upperBound
        } else {
            spans.append(.init(logical: length..<end, sources: [source], linear: true))
        }
        text += value
        length = end
    }

    private static func isCollapsible(_ unit: UInt8) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0a || unit == 0x0c || unit == 0x0d
    }
}
