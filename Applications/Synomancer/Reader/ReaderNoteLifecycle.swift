import Foundation

struct ReaderNoteLifecycle: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable {
        case active, trashed, retired
    }

    let noteID: UUID
    let phase: Phase
    let changedAt: Date
    let frontier: [UUID]
    let revision: ReaderManualStatusRevision

    var isValid: Bool {
        revision.sequence > 0 && changedAt.timeIntervalSinceReferenceDate.isFinite
            && (phase == .retired ? (1...ReaderNoteRevision.maximumBlocks).contains(frontier.count) : frontier.isEmpty)
            && frontier == Set(frontier).sorted { $0.uuidString < $1.uuidString }
    }

    func recoverableVersions(_ heads: [ReaderNoteRevision], history: [ReaderNoteRevision]) -> [ReaderNoteRevision] {
        guard phase == .retired else { return [] }
        let versions = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        var seen = Set<UUID>()
        var ancestry = frontier
        while let id = ancestry.popLast() {
            guard seen.insert(id).inserted else { continue }
            // An incomplete frontier cannot distinguish a late ancestor from a concurrent edit.
            guard let revision = versions[id] else { return [] }
            ancestry.append(contentsOf: revision.parents)
        }
        return heads.filter { revision in
            if seen.contains(revision.id) { return false }
            if case .merge = revision.appendHistory {
                return !revision.parents.allSatisfy(seen.contains)
            }
            return true
        }
    }
}
