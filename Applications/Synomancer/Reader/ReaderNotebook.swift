import Foundation

struct ReaderNotebook: Codable, Equatable, Identifiable, Sendable {
    static let defaultID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static var defaultNotebook: Self {
        .init(id: defaultID, name: String(localized: "Default Notebook"), redirect: nil,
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

    static func nextRevision(after previous: ReaderManualStatusRevision? = nil) throws -> ReaderManualStatusRevision {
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
    let notebooks: [ReaderNotebook]

    init(notes: [ReaderPersonalNote], notebooks: [ReaderNotebook], placements: [ReaderNotePlacement]) {
        let records = Dictionary(uniqueKeysWithValues: notebooks.map { ($0.id, $0) })
        let memberships = Dictionary(uniqueKeysWithValues: placements.map { ($0.noteID, $0.notebookID) })
        self.notes = notes.map { note in
            var note = note
            note.notebookID = Self.destination(of: memberships[note.id] ?? ReaderNotebook.defaultID, in: records)
            return note
        }
        self.notebooks = [ReaderNotebook.defaultNotebook] + notebooks.filter { $0.redirect == nil }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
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
        case .invalidName: String(localized: "Enter a notebook name of up to 256 UTF-8 bytes.")
        case .unavailable: String(localized: "This notebook is unavailable. Choose an available notebook.")
        case .cannotRemoveDefault: String(localized: "The default notebook is always available.")
        }
    }
}
