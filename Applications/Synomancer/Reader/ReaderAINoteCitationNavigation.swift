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

enum ReaderAINoteCitationError: LocalizedError {
    case sourceUnavailable, editionChanged, passageUnavailable

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable: String(localized: "The cited book is unavailable.")
        case .editionChanged: String(localized: "This citation names a different version of the book. Open the cited version and try again.")
        case .passageUnavailable: String(localized: "The original passage could not be verified in this version.")
        }
    }
}

extension EnvironmentValues {
    @Entry var readerAINoteCitationRequest: ReaderAINoteCitationRequest? = nil
    @Entry var openReaderAINoteCitation: (@MainActor (ReaderAINoteReference) async throws -> Void)? = nil
}
