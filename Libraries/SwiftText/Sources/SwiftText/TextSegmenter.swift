import Foundation

/// Pulls readable fragments while retaining the host's UTF-16 display positions.
public struct TextSegmenter: Sendable {
    public struct Fragment: Sendable {
        public let text: String
        public let range: Range<Int>
        public let language: String?
    }

    private struct LanguageRun: Sendable {
        let start: Int
        let language: String?
    }

    private let text: String
    private let paragraphs: [(range: Range<Int>, separator: String)]
    private let languages: [LanguageRun]
    /// The UTF-16 extent of the logical text, including gaps between readable spans.
    public var bounds: Range<Int> { 0..<text.utf16.count }

    public init(_ unit: TextUnit) throws {
        text = unit.text
        let source = unit.text
        paragraphs = unit.spans.map { span in
            let range = NSRange(span.range, in: source)
            return (range.location..<NSMaxRange(range), span.separator)
        }
        let tags = try unit.speechLanguages()
        var runs: [LanguageRun] = [.init(start: 0, language: unit.language)]
        for (index, tag) in tags.sorted(by: { $0.key < $1.key }) {
            let start = index.utf16Offset(in: source)
            let value = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            let language = value.isEmpty ? nil : value
            if start == 0 {
                runs[0] = .init(start: start, language: language)
            } else if runs.last?.language?.lowercased() != language?.lowercased() {
                runs.append(.init(start: start, language: language))
            }
        }
        languages = runs
    }

    /// Convert a logical UTF-16 range to UTF-8 byte offsets in the same source.
    public func utf8Range(for range: Range<Int>) throws -> Range<Int> {
        try validate(range)
        let utf8 = text.utf8
        let start = String.Index(utf16Offset: range.lowerBound, in: text)
        let end = String.Index(utf16Offset: range.upperBound, in: text)
        guard let lower = start.samePosition(in: utf8), let upper = end.samePosition(in: utf8) else {
            throw TextExtractionError.invalidRange
        }
        return utf8.distance(from: utf8.startIndex, to: lower)..<utf8.distance(from: utf8.startIndex, to: upper)
    }

    /// Join selected paragraphs in reading order without splitting language runs.
    public func text(in limits: Range<Int>, render: ((Fragment) -> String)? = nil) throws -> String {
        try validate(limits)
        let source = text as NSString
        var result = ""
        for paragraph in paragraphs where paragraph.range.overlaps(limits) {
            try Task.checkCancellation()
            let range = paragraph.range.clamped(to: limits)
            guard !range.isEmpty else { continue }
            let fragment = Fragment(text: source.substring(with: NSRange(range)), range: range,
                                    language: languages[languageIndex(at: range.lowerBound)].language)
            let value = render?(fragment) ?? fragment.text
            guard !value.isEmpty else { continue }
            if !result.isEmpty { result += paragraph.separator }
            result += value
        }
        return result
    }

    /// Pull the next nonblank segment, optionally bounded by a sentence or physical page.
    public func next(in limits: Range<Int>, bySentence: Bool = false, byLanguageRun: Bool = true,
                     pageEnd: (Int) -> Int? = { _ in nil },
                     render: ((Fragment) -> String)? = nil) throws -> Fragment? {
        try validate(limits)
        let source = text as NSString
        guard !limits.isEmpty else { return nil }
        let first = Self.firstIndex(in: paragraphs) { $0.range.upperBound > limits.lowerBound }
        var languageIndex = languageIndex(at: limits.lowerBound)
        for paragraph in paragraphs[first...] {
            try Task.checkCancellation()
            guard paragraph.range.lowerBound < limits.upperBound else { break }
            let clipped = paragraph.range.clamped(to: limits)
            var lower = clipped.lowerBound
            let limit = clipped.upperBound
            while lower < limit {
                while languageIndex + 1 < languages.count, languages[languageIndex + 1].start <= lower {
                    languageIndex += 1
                }
                var upper = limit
                if byLanguageRun, languageIndex + 1 < languages.count {
                    upper = min(upper, languages[languageIndex + 1].start)
                }
                if let boundary = pageEnd(lower), lower < boundary, boundary < upper {
                    let grapheme = source.rangeOfComposedCharacterSequence(at: boundary)
                    upper = min(upper, grapheme.location == boundary ? boundary : NSMaxRange(grapheme))
                }
                if bySentence, let sentence = Self.sentenceRanges(in: source, range: NSRange(lower..<upper), firstOnly: true).first {
                    upper = NSMaxRange(sentence)
                }
                let range = lower..<upper
                let fragment = Fragment(text: source.substring(with: NSRange(range)), range: range,
                                        language: languages[languageIndex].language)
                let value = render?(fragment) ?? fragment.text
                if !value.allSatisfy(\.isWhitespace) {
                    return Fragment(text: value, range: range, language: fragment.language)
                }
                lower = upper
            }
        }
        return nil
    }

    private func validate(_ limits: Range<Int>) throws {
        guard limits.lowerBound >= bounds.lowerBound, limits.upperBound <= bounds.upperBound else {
            throw TextExtractionError.invalidRange
        }
    }

    private func languageIndex(at offset: Int) -> Int {
        Self.firstIndex(in: languages) { $0.start > offset } - 1
    }

    public static func sentenceRanges(in source: NSString, range: NSRange, firstOnly: Bool = false) -> [NSRange] {
        guard range.length > 0 else { return [] }
        var result: [NSRange] = []
        var start = range.location
        source.enumerateSubstrings(in: range, options: [.bySentences, .substringNotRequired]) { _, _, enclosing, stop in
            let end = min(NSMaxRange(range), NSMaxRange(enclosing))
            guard end > start else { return }
            result.append(NSRange(start..<end))
            start = end
            if firstOnly { stop.pointee = true }
        }
        if start < NSMaxRange(range), !firstOnly || result.isEmpty {
            result.append(NSRange(start..<NSMaxRange(range)))
        }
        return result
    }

    private static func firstIndex<Value>(in values: [Value], matching predicate: (Value) -> Bool) -> Int {
        var lower = 0
        var upper = values.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(values[middle]) { upper = middle }
            else { lower = middle + 1 }
        }
        return lower
    }
}
