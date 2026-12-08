import Foundation
import Observation

struct ReaderWebAppearance: Codable, Equatable, Sendable {
    enum Theme: String, Codable, Sendable { case light, paper, dark }
    enum Flow: String, Codable, Sendable { case paginated, scrolled }
    enum Font: String, Codable, Sendable { case publication, serif, sansSerif }
    enum LineSpacing: String, Codable, Sendable {
        case publication, compact, regular, relaxed

        func additionalLeading(at fontSize: CGFloat, publicationLineHeight: CGFloat? = nil) -> CGFloat {
            switch self {
            case .publication: max(0, (publicationLineHeight ?? fontSize * 1.24) - fontSize * 1.14)
            case .compact: 0
            case .regular: fontSize * 0.15
            case .relaxed: fontSize * 0.36
            }
        }
    }
    enum LetterSpacing: String, Codable, Sendable { case publication, tight, regular, wide }
    enum Margins: String, Codable, Sendable { case publication, narrow, regular, wide }
    enum Columns: String, Codable, Sendable { case automatic, single, double }
    enum FixedZoom: String, Codable, Sendable { case fitPage, fitWidth, actualSize }
    enum PageTurnEffect: String, Codable, Sendable { case curl, instant }

    var theme: Theme = .light
    var flow: Flow = .paginated
    var font: Font = .publication
    var textSize = 100
    var lineSpacing: LineSpacing = .publication
    var letterSpacing: LetterSpacing = .publication
    var margins: Margins = .publication
    var columns: Columns = .automatic
    var fixedZoom: FixedZoom = .fitPage
    var pageTurnEffect: PageTurnEffect?

    static let textSizes = 70...220

    mutating func restorePublicationTypography() {
        font = .publication
        textSize = 100
        lineSpacing = .publication
        letterSpacing = .publication
        margins = .publication
        columns = .automatic
    }
}

@MainActor
@Observable
final class ReaderWebAppearanceStore {
    private struct Key: Hashable {
        let directory: URL
        let book: ReaderBookGeneration
    }

    private struct Write {
        let id: UUID
        let task: Task<Void, Never>
    }

    // New tabs and edition switches can open the same SQLite library through different actors.
    private static var writes: [Key: Write] = [:]
    private let library: ReaderLibrary
    @ObservationIgnored private var key: Key?
    var error: String?

    init(library: ReaderLibrary) {
        self.library = library
    }

    func load(for book: ReaderBookGeneration) async -> ReaderWebAppearance {
        do {
            let key = Key(directory: try await library.webAppearanceDirectory(), book: book)
            try Task.checkCancellation()
            self.key = key
            while let write = Self.writes[key] {
                await write.task.value
                try Task.checkCancellation()
            }
            return try await library.webAppearance(for: book.bookID)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
            return .init()
        }
    }

    func save(_ appearance: ReaderWebAppearance, for book: ReaderBookGeneration) {
        guard let key, key.book == book else { return }
        let previous = Self.writes[key]?.task
        let id = UUID()
        let task = Task { [weak self, library] in
            await previous?.value
            guard Self.writes[key]?.id == id else { return }
            defer { if Self.writes[key]?.id == id { Self.writes[key] = nil } }
            do {
                try await library.saveWebAppearance(appearance, for: book.bookID, expectedGeneration: book.number)
            } catch {
                if Self.writes[key]?.id == id, self?.key == key { self?.error = error.localizedDescription }
            }
        }
        Self.writes[key] = Write(id: id, task: task)
    }
}
