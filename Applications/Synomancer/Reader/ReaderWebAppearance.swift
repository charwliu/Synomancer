import EBookLayout
import Foundation
import Observation

typealias ReaderWebAppearance = LayoutAppearance

extension ReaderWebAppearance {
    /// Legacy records omit both the old default (Core Text) and the drawing
    /// preference. Once saved, a drawing choice distinguishes explicit Core Text.
    func resolvedForEPUB() -> Self {
        guard epubDrawingBackend == nil else { return self }
        var result = self
        result.textBackend = .harfBuzz
        result.epubDrawingBackend = .metal
        return result
    }

    var layoutSettings: Self {
        var copy = self
        copy.epubDrawingBackend = nil
        return copy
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

    func load(for book: ReaderBookGeneration, epub: Bool = false) async -> ReaderWebAppearance {
        let settings = await storedAppearance(for: book)
        return epub ? settings.resolvedForEPUB() : settings.layoutSettings
    }

    private func storedAppearance(for book: ReaderBookGeneration) async -> ReaderWebAppearance {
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
