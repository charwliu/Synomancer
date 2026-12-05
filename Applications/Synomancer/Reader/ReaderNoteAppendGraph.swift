import Foundation

/// Merge revisions are snapshots of the authored operations. They only add an ordering constraint
/// if someone saves a new operation while viewing the snapshot.
struct ReaderNoteAppendGraph {
    private struct Chunk {
        let revision: ReaderNoteRevision
        let predecessors: [UUID]
        let bytes: Data
        let answer: ReaderAINoteAnswerBlock
    }

    let versions: [ReaderNoteRevision]
    let newSnapshots: [ReaderNoteRevision]

    init(_ revisions: [ReaderNoteRevision]) throws {
        var ready = Dictionary(uniqueKeysWithValues: revisions.filter { $0.appendHistory == nil }.map { ($0.id, $0) })
        let stored = Set(revisions.map(\.id))
        var snapshots: [UUID: ReaderNoteRevision] = [:]
        var chunks: [UUID: Chunk] = [:]
        var pending = revisions.filter { $0.appendHistory != nil }
        while !pending.isEmpty {
            var waiting: [ReaderNoteRevision] = []
            for revision in pending {
                guard let history = revision.appendHistory, let base = ready[history.baseID] else {
                    waiting.append(revision)
                    continue
                }
                guard base.appendHistory == nil else { throw ReaderFailure.invalidCloudData }
                switch history {
                case .append(_, let observed):
                    guard let parentID = revision.parents.first else { throw ReaderFailure.invalidCloudData }
                    if let observed, ready[parentID] == nil {
                        guard observed.allSatisfy({ chunks[$0] != nil }) else {
                            waiting.append(revision)
                            continue
                        }
                        guard let snapshot = try Self.merge(base: base, heads: observed, chunks: chunks),
                              snapshot.id == parentID, snapshot.parents == observed else { throw ReaderFailure.invalidCloudData }
                        ready[parentID] = snapshot
                        if !stored.contains(parentID) { snapshots[parentID] = snapshot }
                    }
                    guard let parent = ready[parentID] else {
                        waiting.append(revision)
                        continue
                    }
                    if case .merge = parent.appendHistory {
                        guard observed == parent.parents else { throw ReaderFailure.invalidCloudData }
                    } else if observed != nil {
                        throw ReaderFailure.invalidCloudData
                    }
                    guard (parent.appendHistory?.baseID ?? parent.id) == base.id else { throw ReaderFailure.invalidCloudData }
                    chunks[revision.id] = try Self.chunk(revision, following: parent, bindingBase: base)
                case .merge:
                    guard revision.parents.allSatisfy({ chunks[$0] != nil }) else {
                        waiting.append(revision)
                        continue
                    }
                    guard let expected = try Self.merge(base: base, heads: revision.parents, chunks: chunks),
                          try expected.matchesCompatibleRevision(revision) else { throw ReaderFailure.invalidCloudData }
                }
                ready[revision.id] = revision
            }
            if waiting.count == pending.count { break }
            pending = waiting
        }

        let authored = ready.values.filter { revision in
            if case .merge = revision.appendHistory { return false }
            return true
        }
        var superseded = Set<UUID>()
        for revision in authored {
            for parent in revision.parents {
                if let snapshot = ready[parent], case .merge = snapshot.appendHistory {
                    superseded.formUnion(snapshot.parents)
                } else {
                    superseded.insert(parent)
                }
            }
        }
        let heads = authored.filter { !superseded.contains($0.id) }
        if heads.count >= 2, let baseID = heads.first?.appendHistory?.baseID, let base = ready[baseID],
           heads.allSatisfy({ $0.appendHistory?.baseID == baseID }),
           let revision = try Self.merge(base: base, heads: heads.map(\.id), chunks: chunks) {
            if !stored.contains(revision.id) { snapshots[revision.id] = revision }
            versions = [revision]
        } else {
            versions = heads
        }
        newSnapshots = Array(snapshots.values)
    }

    private static func chunk(_ revision: ReaderNoteRevision, following parent: ReaderNoteRevision,
                              bindingBase: ReaderNoteRevision) throws -> Chunk {
        guard revision.noteID == parent.noteID, revision.title == parent.title,
              revision.createdAt == parent.createdAt, revision.isPrivate == parent.isPrivate,
              revision.gitCommit == nil, ReaderNoteExcerpt.matchesAcrossOCRVersions(revision.excerpts, parent.excerpts),
              revision.source.starts(with: parent.source),
              var answer = revision.aiAnswerBlocks?.last, answer.operation == revision.id,
              Array(revision.aiAnswerBlocks?.dropLast() ?? []) == (parent.aiAnswerBlocks ?? []),
              answer.noteBytes.lowerBound > parent.source.count else { throw ReaderFailure.invalidCloudData }
        if let bindings = revision.wikiLinkBindings {
            guard bindings == ReaderNoteLinkBinding.preservingAppend(from: bindingBase, in: revision.source) else {
                throw ReaderFailure.invalidCloudData
            }
        }
        if let embeds = revision.embedBindings {
            guard embeds == ReaderNoteEmbedBinding.preservingAppend(from: bindingBase, in: revision.source) else {
                throw ReaderFailure.invalidCloudData
            }
        }
        let bytes = Data(revision.source.dropFirst(parent.source.count))
        guard bytes.starts(with: "\n\n### ".utf8) else { throw ReaderFailure.invalidCloudData }
        let offset = parent.source.count
        answer.noteBytes = (answer.noteBytes.lowerBound - offset)..<(answer.noteBytes.upperBound - offset)
        let predecessors: [UUID]
        switch parent.appendHistory {
        case .append: predecessors = [parent.id]
        case .merge: predecessors = parent.parents
        case nil: predecessors = []
        }
        return Chunk(revision: revision, predecessors: predecessors, bytes: bytes, answer: answer)
    }

    private static func merge(base: ReaderNoteRevision, heads: [UUID], chunks: [UUID: Chunk]) throws -> ReaderNoteRevision? {
        var operations = Set<UUID>()
        var queue = heads
        var children: [UUID: [UUID]] = [:]
        while let id = queue.popLast() {
            guard operations.insert(id).inserted else { continue }
            guard let chunk = chunks[id], chunk.revision.appendHistory?.baseID == base.id else {
                throw ReaderFailure.invalidCloudData
            }
            for previous in chunk.predecessors {
                children[previous, default: []].append(id)
                queue.append(previous)
            }
        }
        let ids = operations.sorted { $0.uuidString < $1.uuidString }
        let frontier = ids.filter { children[$0] == nil }
        guard frontier.count >= 2 else { return nil }
        let ranks = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        var remaining = ids.map { chunks[$0]?.predecessors.count ?? 0 }
        var available = Set(remaining.indices.filter { remaining[$0] == 0 })
        var ordered: [UUID] = []
        var bytes = base.source
        var answers = base.aiAnswerBlocks ?? []
        var modifiedAt: Date?
        while let rank = available.min(), let chunk = chunks[ids[rank]] {
            available.remove(rank)
            let offset = bytes.count
            guard chunk.bytes.count <= ReaderNoteRevision.maximumBodyBytes - offset else { return nil }
            // Reordering an answer with an open fence would hide the following saved answers.
            if ordered.count + 1 != ids.count,
               ReaderAIAnswer.unclosedCodeFence(in: String(decoding: chunk.bytes, as: UTF8.self)) != nil {
                return nil
            }
            bytes.append(chunk.bytes)
            var answer = chunk.answer
            answer.noteBytes = (offset + answer.noteBytes.lowerBound)..<(offset + answer.noteBytes.upperBound)
            answers.append(answer)
            let id = chunk.revision.id
            ordered.append(id)
            modifiedAt = max(modifiedAt ?? chunk.revision.modifiedAt, chunk.revision.modifiedAt)
            for child in children[id, default: []] {
                guard let index = ranks[child] else { throw ReaderFailure.invalidCloudData }
                remaining[index] -= 1
                if remaining[index] == 0 { available.insert(index) }
            }
        }
        guard ordered.count == ids.count, let modifiedAt else { throw ReaderFailure.invalidCloudData }
        do {
            let revision = try ReaderNoteRevision(merging: base, parents: frontier, operations: ordered, source: bytes,
                                                  answers: answers, modifiedAt: modifiedAt)
            guard try JSONEncoder().encode(revision).count <= ReaderNoteRevision.maximumPayloadBytes else { return nil }
            return revision
        } catch ReaderNoteError.tooLarge {
            return nil
        }
    }
}
