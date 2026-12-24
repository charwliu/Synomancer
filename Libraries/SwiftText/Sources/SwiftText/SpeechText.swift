import Foundation

/// Pulls readable fragments while retaining the host's UTF-16 display positions.
public struct SpeechText: Sendable {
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
    private let paragraphs: [Range<Int>]
    private let languages: [LanguageRun]

    public init(_ unit: TextUnit) throws {
        text = unit.text
        let source = unit.text
        paragraphs = unit.spans.map {
            let range = NSRange($0.range, in: source)
            return range.location..<NSMaxRange(range)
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

    /// The caller can further bound a fragment to a physical page, or supply
    /// spoken text for a logical range that includes rendered attachments.
    public func next(in limits: Range<Int>, bySentence: Bool = false,
                     pageEnd: (Int) -> Int? = { _ in nil },
                     spokenText: ((Range<Int>) -> String)? = nil) throws -> Fragment? {
        let source = text as NSString
        guard limits.lowerBound >= 0, limits.upperBound <= source.length else {
            throw TextExtractionError.invalidRange
        }
        guard !limits.isEmpty else { return nil }
        let first = Self.firstIndex(in: paragraphs) { $0.upperBound > limits.lowerBound }
        var languageIndex = Self.firstIndex(in: languages) { $0.start > limits.lowerBound } - 1
        for paragraph in paragraphs[first...] {
            try Task.checkCancellation()
            guard paragraph.lowerBound < limits.upperBound else { break }
            var lower = max(paragraph.lowerBound, limits.lowerBound)
            let limit = min(paragraph.upperBound, limits.upperBound)
            while lower < limit {
                while languageIndex + 1 < languages.count, languages[languageIndex + 1].start <= lower {
                    languageIndex += 1
                }
                var upper = limit
                if languageIndex + 1 < languages.count { upper = min(upper, languages[languageIndex + 1].start) }
                if let boundary = pageEnd(lower), lower < boundary, boundary < upper {
                    let grapheme = source.rangeOfComposedCharacterSequence(at: boundary)
                    upper = min(upper, grapheme.location == boundary ? boundary : NSMaxRange(grapheme))
                }
                if bySentence, let sentence = Self.sentenceRanges(in: source, range: NSRange(lower..<upper), firstOnly: true).first {
                    upper = NSMaxRange(sentence)
                }
                let range = lower..<upper
                let spoken = spokenText?(range) ?? source.substring(with: NSRange(range))
                    .replacingOccurrences(of: "\u{00AD}", with: "", options: .literal)
                if !spoken.allSatisfy(\.isWhitespace) {
                    return Fragment(text: spoken, range: range, language: languages[languageIndex].language)
                }
                lower = upper
            }
        }
        return nil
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
