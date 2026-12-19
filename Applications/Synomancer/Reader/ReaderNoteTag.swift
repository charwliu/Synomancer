import Foundation

struct ReaderNoteTag: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var deleted: Bool
    var revision: ReaderManualStatusRevision

    var isValid: Bool { revision.sequence > 0 && ReaderNotebook.validName(name) }
}

struct ReaderNoteTagLink: Codable, Equatable, Sendable {
    let noteID: UUID
    let tagID: UUID
    let attached: Bool
    let revision: ReaderManualStatusRevision

    var recordID: String { Self.recordID(noteID: noteID, tagID: tagID) }

    static func recordID(noteID: UUID, tagID: UUID) -> String {
        "\(noteID.uuidString).\(tagID.uuidString)"
    }
}

struct ReaderNotePin: Codable, Equatable, Sendable {
    let noteID: UUID
    let pinned: Bool
    let revision: ReaderManualStatusRevision
}

enum ReaderNoteTagError: LocalizedError {
    case invalidName, unavailable

    var errorDescription: String? {
        switch self {
        case .invalidName: String(appLocalized: "Enter a tag name of up to 256 UTF-8 bytes.")
        case .unavailable: String(appLocalized: "This tag is unavailable.")
        }
    }
}
