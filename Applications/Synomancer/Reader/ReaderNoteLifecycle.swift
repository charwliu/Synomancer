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

    func retiredRevisionIDs(history: [ReaderNoteRevision], markers: [ReaderRetiredNoteRevision]) -> Set<UUID>? {
        guard phase == .retired else { return nil }
        var parents = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0.parents) })
        for marker in markers { parents[marker.id] = marker.parents }
        var seen = Set<UUID>()
        var ancestry = frontier
        while let id = ancestry.popLast() {
            guard seen.insert(id).inserted else { continue }
            // An incomplete frontier cannot distinguish a late ancestor from a concurrent edit.
            guard let ancestors = parents[id] else { return nil }
            ancestry.append(contentsOf: ancestors)
        }
        // A concurrent retirement can already have discarded a different observed branch.
        seen.formUnion(markers.map(\.id))
        return seen
    }

    func recoverableVersions(history: [ReaderNoteRevision], markers: [ReaderRetiredNoteRevision]) -> [ReaderNoteRevision] {
        guard let retired = retiredRevisionIDs(history: history, markers: markers) else { return [] }
        let snapshots = Dictionary(uniqueKeysWithValues: history.compactMap { revision -> (UUID, [UUID])? in
            if case .merge = revision.appendHistory { return (revision.id, revision.parents) }
            return nil
        })
        let authored = history.filter { snapshots[$0.id] == nil && !retired.contains($0.id) }
        let superseded = Set(authored.flatMap { revision in
            revision.parents.flatMap { parent in
                if let merged = snapshots[parent] { return merged }
                if case .append(_, let observed) = revision.appendHistory, let observed { return observed }
                return [parent]
            }
        })
        return authored.filter { !superseded.contains($0.id) }.sorted {
            ($0.modifiedAt, $0.id.uuidString) > ($1.modifiedAt, $1.id.uuidString)
        }
    }
}

/// A durable replacement for the body of a discarded immutable revision.
struct ReaderRetiredNoteRevision: Codable, Equatable, Sendable {
    let id: UUID
    let noteID: UUID
    let parents: [UUID]
    let sourceDigest: Data

    init(_ revision: ReaderNoteRevision) {
        id = revision.id
        noteID = revision.noteID
        parents = revision.parents
        sourceDigest = revision.sourceDigest
    }

    var isValid: Bool {
        sourceDigest.count == 32 && parents.count <= ReaderNoteRevision.maximumParents
            && !parents.contains(id) && parents == Set(parents).sorted { $0.uuidString < $1.uuidString }
    }
}
