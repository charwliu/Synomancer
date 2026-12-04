import SwiftUI

struct ReaderAINoteCitationRequest: Identifiable {
    let id: UUID
    let reference: ReaderSourceCitation
    let finish: @MainActor (Bool) -> Void
}

struct ReaderAINoteCitationLoad: Hashable {
    let request: UUID?
    let ready: Bool
}

extension EnvironmentValues {
    @Entry var readerAINoteCitationRequest: ReaderAINoteCitationRequest? = nil
    @Entry var openReaderAINoteCitation: (@MainActor (ReaderAINoteReference) async throws -> Void)? = nil
    @Entry var openReaderSourceCitation: (@MainActor (ReaderSourceCitation) async throws -> Void)? = nil
    @Entry var saveReaderNoteExcerpt: (@MainActor (ReaderNoteExcerptDraft) -> Void)? = nil
    @Entry var addEbookSelectionToNote: (@MainActor () -> Void)? = nil
    @Entry var openReaderNotePassage: (@MainActor (ReaderAICitationTarget) async throws -> Void)? = nil
}
