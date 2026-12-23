import Foundation

/// Reads the original paragraphs of one selected revision, independently of the visible page.
@MainActor
final class EBookSpeech {
    typealias Position = SpeechReadingStream.Position
    typealias Segment = SpeechReadingStream.Segment

    private struct LanguageRun {
        var end: Int
        let language: String?
    }

    private struct Chapter {
        let value: EBookChapter
        let source: NSString
        let paragraphs: [Range<Int>]
        let languages: [LanguageRun]

        init(_ value: EBookChapter, language: String?) {
            self.value = value
            let source = value.text.string as NSString
            self.source = source
            paragraphs = value.narrationParagraphs()
            var runs: [LanguageRun] = []
            var scopes: [LanguageRun] = [.init(end: value.text.length, language: language)]
            var offset = 0

            func advance(to end: Int, language: String?) {
                guard offset < end else { return }
                if let last = runs.indices.last, runs[last].language?.lowercased() == language?.lowercased() {
                    runs[last].end = end
                } else {
                    runs.append(.init(end: end, language: language))
                }
                offset = end
            }

            func characterBoundary(_ offset: Int) -> Int {
                guard offset > 0, offset < source.length else { return offset }
                let character = source.rangeOfComposedCharacterSequence(at: offset)
                // Keep a grapheme together if an inline element starts with its combining mark.
                return character.location == offset ? offset : NSMaxRange(character)
            }

            // Parser element ranges are in document order, with enclosing ranges before their children.
            for element in value.elements where !element.range.isEmpty {
                guard let tag = element.attributes["xml:lang"] ?? element.attributes["lang"] else { continue }
                let start = characterBoundary(element.range.lowerBound)
                let end = characterBoundary(element.range.upperBound)
                guard start < end else { continue }
                while scopes.count > 1, let scope = scopes.last, scope.end <= start {
                    advance(to: scope.end, language: scope.language)
                    scopes.removeLast()
                }
                advance(to: start, language: scopes.last?.language)
                let tagValue = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                scopes.append(.init(end: end, language: tagValue.isEmpty ? nil : tagValue))
            }
            for scope in scopes.reversed() { advance(to: scope.end, language: scope.language) }
            languages = runs
        }
    }

    private let start: Position
    private let end: Position?
    private let linearSections: [Bool]
    private let language: String?
    private let bySentence: Bool
    private let pageEnd: (EBookChapter, Int) -> Int?
    private let loadChapter: @MainActor (Int) async throws -> EBookChapter
    private var cachedChapter: Chapter?

    init(start: Position, end: Position?, publication: any ReaderReflowPublication, currentChapter: EBookChapter,
         bySentence: Bool = false, pageEnd: @escaping (EBookChapter, Int) -> Int? = { _, _ in nil },
         loadChapter: @escaping @MainActor (Int) async throws -> EBookChapter) {
        self.start = start
        self.end = end
        self.linearSections = publication.spine.map(\.isLinear)
        self.language = publication.language
        self.bySentence = bySentence
        self.pageEnd = pageEnd
        self.loadChapter = loadChapter
        self.cachedChapter = Chapter(currentChapter, language: publication.language)
    }

    func stream() -> SpeechReadingStream {
        SpeechReadingStream(start: start, load: segment(after:))
    }

    func segment(after position: Position) async throws -> Segment? {
        let last = end?.section ?? (linearSections.count - 1)
        guard linearSections.indices.contains(position.section), linearSections.indices.contains(last),
              position.section <= last else { return nil }
        for section in position.section...last {
            try Task.checkCancellation()
            let lower = section == position.section ? position.offset : 0
            if let end, section == end.section, lower >= end.offset { return nil }
            guard section == start.section || section == end?.section || linearSections[section] else { continue }
            let chapter: Chapter
            if let cachedChapter, cachedChapter.value.spineIndex == section {
                chapter = cachedChapter
            } else {
                let loaded = try await loadChapter(section)
                try Task.checkCancellation()
                guard loaded.spineIndex == section else { throw EPUBError.invalidPackage }
                chapter = Chapter(loaded, language: language)
                cachedChapter = chapter
            }
            let text = chapter.value.text
            let upper = end.flatMap { $0.section == section ? $0.offset : nil } ?? text.length
            guard text.isScalarBoundary(lower), text.isScalarBoundary(upper) else {
                throw EPUBError.invalidPackage
            }
            if let segment = segment(in: chapter, lower: lower, upper: upper) { return segment }
        }
        return nil
    }

    private func segment(in chapter: Chapter, lower: Int, upper: Int) -> Segment? {
        let paragraphs = chapter.paragraphs
        let section = chapter.value.spineIndex
        let firstParagraph = firstIndex(in: paragraphs, endingAfter: lower, endAt: \.upperBound)
        var languageIndex = firstIndex(in: chapter.languages, endingAfter: lower, endAt: \.end)
        for paragraph in paragraphs[firstParagraph...] {
            guard paragraph.lowerBound < upper else { break }
            var from = max(lower, paragraph.lowerBound)
            let limit = min(upper, paragraph.upperBound)
            while from < limit, languageIndex < chapter.languages.count {
                let run = chapter.languages[languageIndex]
                if run.end <= from {
                    languageIndex += 1
                    continue
                }
                var to = min(limit, run.end)
                if let boundary = pageEnd(chapter.value, from), from < boundary, boundary < to {
                    let character = chapter.source.rangeOfComposedCharacterSequence(at: boundary)
                    to = min(to, character.location == boundary ? boundary : NSMaxRange(character))
                }
                if bySentence, let sentence = SpeechReadingStream.sentenceRanges(
                    in: chapter.source, range: NSRange(from..<to), firstOnly: true
                ).first {
                    to = NSMaxRange(sentence)
                }
                let text = chapter.source.substring(with: NSRange(from..<to))
                    .replacingOccurrences(of: "\u{00AD}", with: "", options: .literal)
                if !text.allSatisfy(\.isWhitespace) {
                    return Segment(text: text, language: run.language, start: .init(section: section, offset: from),
                                   end: .init(section: section, offset: to))
                }
                from = to
            }
        }
        return nil
    }

    private func firstIndex<Value>(in values: [Value], endingAfter offset: Int, endAt: KeyPath<Value, Int>) -> Int {
        var index = 0
        var end = values.count
        while index < end {
            let middle = index + (end - index) / 2
            if values[middle][keyPath: endAt] <= offset { index = middle + 1 }
            else { end = middle }
        }
        return index
    }
}
