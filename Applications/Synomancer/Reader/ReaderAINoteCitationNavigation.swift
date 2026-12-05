import SwiftUI

struct ReaderAINoteCitationRequest: Identifiable, Equatable {
    let id: UUID
    let reference: ReaderSourceCitation
    let finish: @MainActor (Bool) -> Void

    func matches(_ scope: ReaderBookGeneration, revision: String?) -> Bool {
        reference.source == .book(scope, revision: revision?.lowercased())
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

struct ReaderAINoteCitationLoad: Hashable {
    let request: UUID?
    let ready: Bool
}

// The owner identifies one mounted reader. Its action reads the reader's live state when invoked.
struct ReaderAction<Input>: Equatable {
    let owner: UUID
    let perform: @MainActor (Input) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.owner == rhs.owner }

    @MainActor
    func callAsFunction(_ input: Input) { perform(input) }
}

extension ReaderAction where Input == Void {
    @MainActor
    func callAsFunction() { perform(()) }
}

struct ReaderAsyncAction<Input>: Equatable {
    let owner: UUID
    let perform: @MainActor (Input) async throws -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.owner == rhs.owner }

    @MainActor
    func callAsFunction(_ input: Input) async throws { try await perform(input) }
}

extension EnvironmentValues {
    @Entry var readerAINoteCitationRequest: ReaderAINoteCitationRequest? = nil
    @Entry var openReaderSourceCitation: ReaderAsyncAction<ReaderSourceCitation>? = nil
    @Entry var saveReaderNoteExcerpt: ReaderAction<ReaderNoteExcerptDraft>? = nil
    @Entry var addEbookSelectionToNote: ReaderAction<Void>? = nil
    @Entry var openReaderNotePassage: ReaderAsyncAction<ReaderAICitationTarget>? = nil
}
