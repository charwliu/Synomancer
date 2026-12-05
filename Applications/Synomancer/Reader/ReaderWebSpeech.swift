import Foundation

@MainActor
final class ReaderWebSpeech {
    struct Chapter: Decodable {
        struct Passage: Decodable {
            let text: String
            let language: String?
        }

        let index: Int
        let next: Int?
        let passages: [Passage]
    }

    private let loadChapter: @MainActor (Int?) async throws -> Chapter?
    private var cached: Chapter?

    init(loadChapter: @escaping @MainActor (Int?) async throws -> Chapter?) {
        self.loadChapter = loadChapter
    }

    func stream() -> SpeechReadingStream {
        // The first request resolves the saved CFI to its actual spine index.
        SpeechReadingStream(start: .init(section: -1, offset: 0), load: segment(after:))
    }

    private func segment(after position: SpeechReadingStream.Position) async throws -> SpeechReadingStream.Segment? {
        var index: Int? = position.section < 0 ? nil : position.section
        var offset = position.offset
        while true {
            try Task.checkCancellation()
            let chapter: Chapter
            if let cached, cached.index == index {
                chapter = cached
            } else {
                guard let loaded = try await loadChapter(index) else { return nil }
                try Task.checkCancellation()
                guard loaded.index >= 0, index.map({ $0 == loaded.index }) ?? true,
                      loaded.next.map({ $0 > loaded.index }) ?? true else { throw ReaderFailure.invalidFormat }
                cached = loaded
                chapter = loaded
            }
            if chapter.passages.indices.contains(offset) {
                let passage = chapter.passages[offset]
                return .init(text: passage.text, language: passage.language,
                             start: .init(section: chapter.index, offset: offset),
                             end: .init(section: chapter.index, offset: offset + 1))
            }
            guard let next = chapter.next else { return nil }
            index = next
            offset = 0
        }
    }
}
