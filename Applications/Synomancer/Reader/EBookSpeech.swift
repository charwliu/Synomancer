import Foundation
import SwiftText
@_spi(Reader) import SwiftTextEBook

/// Reads the original paragraphs of one selected revision, independently of the visible page.
@MainActor
final class EBookSpeech {
    typealias Position = SpeechReadingStream.Position
    typealias Segment = SpeechReadingStream.Segment

    private struct Chapter {
        let value: EBookChapter
        let speech: TextSegmenter

        init(_ value: EBookChapter, language: String?) throws {
            self.value = value
            speech = try TextSegmenter(TextUnit.ebook(value, language: language))
        }
    }

    private let start: Position
    private let end: Position?
    private let linearSections: [Bool]
    private let language: String?
    private let bySentence: Bool
    private let byLanguageRun: Bool
    private let pageEnd: (EBookChapter, Int) -> Int?
    private let loadChapter: @MainActor (Int) async throws -> EBookChapter
    private let currentChapter: EBookChapter
    private var cachedChapter: Chapter?

    init(start: Position, end: Position?, publication: any ReaderReflowPublication, currentChapter: EBookChapter,
         bySentence: Bool = false, byLanguageRun: Bool = true,
         pageEnd: @escaping (EBookChapter, Int) -> Int? = { _, _ in nil },
         loadChapter: @escaping @MainActor (Int) async throws -> EBookChapter) {
        self.start = start
        self.end = end
        self.linearSections = publication.spine.map(\.isLinear)
        self.language = publication.language
        self.bySentence = bySentence
        self.byLanguageRun = byLanguageRun
        self.pageEnd = pageEnd
        self.loadChapter = loadChapter
        self.currentChapter = currentChapter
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
                let loaded = section == currentChapter.spineIndex ? currentChapter : try await loadChapter(section)
                try Task.checkCancellation()
                guard loaded.spineIndex == section else { throw EPUBError.invalidPackage }
                chapter = try Chapter(loaded, language: language)
                cachedChapter = chapter
            }
            let text = chapter.value.text
            let upper = end.flatMap { $0.section == section ? $0.offset : nil } ?? text.length
            guard text.isScalarBoundary(lower), text.isScalarBoundary(upper) else {
                throw EPUBError.invalidPackage
            }
            if let fragment = try chapter.speech.next(in: lower..<upper, bySentence: bySentence, byLanguageRun: byLanguageRun,
                                                     pageEnd: { pageEnd(chapter.value, $0) }, render: {
                $0.text.replacingOccurrences(of: "\u{00AD}", with: "", options: .literal)
            }) {
                let voiceLanguage: String?
                if fragment.language.flatMap({ Locale.Language(identifier: $0).languageCode?.identifier }) == "en",
                   let paragraph = text.paragraph(containing: fragment.range.lowerBound) {
                    let context = (text.string as NSString).substring(with: NSRange(paragraph))
                    voiceLanguage = SpeechReadingVoice.chineseContextLanguage(for: context, preferredLanguage: language)
                        ?? fragment.language
                } else {
                    voiceLanguage = fragment.language
                }
                return Segment(text: fragment.text, language: voiceLanguage,
                               start: .init(section: section, offset: fragment.range.lowerBound),
                               end: .init(section: section, offset: fragment.range.upperBound))
            }
        }
        return nil
    }
}
