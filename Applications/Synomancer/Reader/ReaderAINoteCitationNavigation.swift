import SwiftUI

struct ReaderAINoteCitationRequest: Identifiable {
    let id: UUID
    let reference: ReaderAINoteReference
    let finish: @MainActor (Bool) -> Void
}

struct ReaderAINoteCitationLoad: Hashable {
    let request: UUID?
    let ready: Bool
}

extension EnvironmentValues {
    @Entry var readerAINoteCitationRequest: ReaderAINoteCitationRequest? = nil
    @Entry var openReaderAINoteCitation: (@MainActor (ReaderAINoteReference) async throws -> Void)? = nil
    @Entry var openReaderNotePassage: (@MainActor (ReaderAICitationTarget) async throws -> Void)? = nil
}
