import Foundation

struct ReaderNotebook: Codable, Equatable, Identifiable, Sendable {
    static let defaultID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static var defaultNotebook: Self {
        .init(id: defaultID, name: String(appLocalized: "Default Notebook"), redirect: nil,
              revision: .init(sequence: 0, id: defaultID))
    }

    let id: UUID
    var name: String
    var redirect: UUID?
    var revision: ReaderManualStatusRevision

    var isDefault: Bool { id == Self.defaultID }

    var isValid: Bool {
        !isDefault && revision.sequence > 0 && redirect != id && Self.validName(name)
    }

    static func validName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name.utf8.count <= 256 && !name.contains(where: \.isNewline)
    }
}

extension ReaderManualStatusRevision {
    static func advancing(after previous: Self? = nil) throws -> Self {
        let sequence = previous?.sequence ?? 0
        guard sequence < Int64.max else { throw ReaderFailure.invalidCloudData }
        return .init(sequence: sequence + 1, id: UUID())
    }
}

struct ReaderNotePlacement: Codable, Equatable, Sendable {
    let noteID: UUID
    let notebookID: UUID
    let revision: ReaderManualStatusRevision
}

struct ReaderNoteShelf: Sendable {
    let notes: [ReaderPersonalNote]
    let trashed: [ReaderPersonalNote]
    let recoveries: [ReaderPersonalNote]
    let notebooks: [ReaderNotebook]
    let tags: [ReaderNoteTag]
    let attachmentRevisions: Set<UUID>

    init(notes: [ReaderPersonalNote], trashed: [ReaderPersonalNote], recoveries: [ReaderPersonalNote],
         notebooks: [ReaderNotebook], placements: [ReaderNotePlacement],
         tags: [ReaderNoteTag], links: [ReaderNoteTagLink], pins: [ReaderNotePin],
         attachmentRevisions: Set<UUID>) {
        let records = Dictionary(uniqueKeysWithValues: notebooks.map { ($0.id, $0) })
        let memberships = Dictionary(uniqueKeysWithValues: placements.map { ($0.noteID, $0.notebookID) })
        let active = tags.filter { !$0.deleted }
        let activeIDs = Set(active.map(\.id))
        let noteTags = Dictionary(grouping: links.filter { $0.attached && activeIDs.contains($0.tagID) }, by: \.noteID)
        let pinned = Set(pins.lazy.filter(\.pinned).map(\.noteID))
        func organizing(_ note: ReaderPersonalNote) -> ReaderPersonalNote {
            var note = note
            note.notebookID = Self.destination(of: memberships[note.id] ?? ReaderNotebook.defaultID, in: records)
            note.tagIDs = Set((noteTags[note.id] ?? []).map(\.tagID))
            note.isPinned = pinned.contains(note.id)
            return note
        }
        self.notes = notes.map(organizing)
        self.trashed = trashed.map(organizing)
        self.recoveries = recoveries.map(organizing)
        self.notebooks = [ReaderNotebook.defaultNotebook] + notebooks.filter { $0.redirect == nil }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        self.tags = active.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        self.attachmentRevisions = attachmentRevisions
    }

    private static func destination(of id: UUID, in records: [UUID: ReaderNotebook]) -> UUID {
        var id = id
        var visited = Set<UUID>()
        while id != ReaderNotebook.defaultID, visited.insert(id).inserted, let notebook = records[id] {
            guard let redirect = notebook.redirect else { return id }
            id = redirect
        }
        return ReaderNotebook.defaultID
    }
}

enum ReaderNotebookError: LocalizedError {
    case invalidName, unavailable, cannotRemoveDefault

    var errorDescription: String? {
        switch self {
        case .invalidName: String(appLocalized: "Enter a notebook name of up to 256 UTF-8 bytes.")
        case .unavailable: String(appLocalized: "This notebook is unavailable. Choose an available notebook.")
        case .cannotRemoveDefault: String(appLocalized: "The default notebook is always available.")
        }
    }
}
