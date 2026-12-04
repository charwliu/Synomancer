import Foundation

/// Reads the original paragraphs of one selected revision, independently of the visible page.
@MainActor
final class ReaderEPUBSpeech {
    typealias Position = SpeechReadingStream.Position
    typealias Segment = SpeechReadingStream.Segment

    private let start: Position
    private let end: Position?
    private let linearSections: [Bool]
    private let language: String?
    private let loadChapter: @MainActor (Int) async throws -> ReaderEPUBChapter
    private var cachedChapter: ReaderEPUBChapter?

    init(start: Position, end: Position?, publication: any ReaderReflowPublication, currentChapter: ReaderEPUBChapter,
         loadChapter: @escaping @MainActor (Int) async throws -> ReaderEPUBChapter) {
        self.start = start
        self.end = end
        self.linearSections = publication.spine.map(\.isLinear)
        self.language = publication.language
        self.loadChapter = loadChapter
        self.cachedChapter = currentChapter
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
            let chapter: ReaderEPUBChapter
            if let cachedChapter, cachedChapter.spineIndex == section {
                chapter = cachedChapter
            } else {
                chapter = try await loadChapter(section)
                try Task.checkCancellation()
                guard chapter.spineIndex == section else { throw ReaderEPUBError.invalidPackage }
                cachedChapter = chapter
            }
            let upper = end.flatMap { $0.section == section ? $0.offset : nil } ?? chapter.text.length
            guard chapter.text.isScalarBoundary(lower), chapter.text.isScalarBoundary(upper) else {
                throw ReaderEPUBError.invalidPackage
            }
            if let segment = segment(in: chapter, lower: lower, upper: upper) { return segment }
        }
        return nil
    }

    private func segment(in chapter: ReaderEPUBChapter, lower: Int, upper: Int) -> Segment? {
        let paragraphs = chapter.text.paragraphs
        var index = 0
        var end = paragraphs.count
        while index < end {
            let middle = index + (end - index) / 2
            if paragraphs[middle].upperBound <= lower { index = middle + 1 }
            else { end = middle }
        }
        let source = chapter.text.string as NSString
        for paragraph in paragraphs[index...] {
            guard paragraph.lowerBound < upper else { break }
            let from = max(lower, paragraph.lowerBound)
            let to = min(upper, paragraph.upperBound)
            guard from < to else { continue }
            let text = source.substring(with: NSRange(from..<to))
            guard !text.allSatisfy(\.isWhitespace) else { continue }
            let language = chapter.elements.last { $0.range.contains(from) }?.language ?? language
            return Segment(text: text, language: language, start: .init(section: chapter.spineIndex, offset: from),
                           end: .init(section: chapter.spineIndex, offset: to))
        }
        return nil
    }
}
