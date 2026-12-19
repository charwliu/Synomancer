import CryptoKit
import Foundation

enum ReaderMarkdownWorkspace {
    struct FileState {
        var revision: String? = nil
        var pending: String? = nil
    }

    struct Result: Sendable {
        var addedRevisions = false
        var issue: String?
    }

    private struct GitEntry: Decodable {
        let commit: String
        let sha256: String

        func commit(matching source: Data) -> String? {
            guard ReaderNoteRevision.isGitCommit(commit),
                  sha256 == SHA256.hash(data: source).map({ String(format: "%02x", $0) }).joined()
            else { return nil }
            return commit
        }
    }

    private enum WorkspaceError: LocalizedError {
        case unmanagedFile, invalidFile

        var errorDescription: String? {
            switch self {
            case .unmanagedFile: String(appLocalized: "A Markdown file is already present with different contents. It has been kept.")
            case .invalidFile: String(appLocalized: "Use a regular UTF-8 Markdown file within the note size limit.")
            }
        }
    }

    static func filename(for id: UUID) -> String { id.uuidString + ".md" }

    static func makeBookmark(_ folder: URL) throws -> Data {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        return try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func resolve(_ bookmark: Data) throws -> URL {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        return try URL(resolvingBookmarkData: bookmark, options: options, bookmarkDataIsStale: &stale)
    }

    static func reconcile(in folder: URL, database: ReaderDatabase) throws -> Result {
        guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileNoSuchFile)
        }
        let revisions = try database.read(.noteRevision, as: ReaderNoteRevision.self)
        let byNote = Dictionary(grouping: revisions, by: \.noteID)
        let manifest = folder.appending(path: ".synomancer-git.json")
        var result = Result()
        let entries: [String: GitEntry]
        do {
            let bytes = try readFile(manifest, limit: 8 * 1024 * 1024)
            entries = try bytes.map { try JSONDecoder().decode([String: GitEntry].self, from: $0) } ?? [:]
        } catch {
            entries = [:]
            result.issue = String(appLocalized: "The Git revision manifest could not be read.")
        }

        for note in try ReaderPersonalNote.grouped(revisions) where !note.versions.contains(where: \.isPrivate) {
            try Task.checkCancellation()
            guard try database.notePhase(note.id) == .active else { continue }
            let name = filename(for: note.id)
            guard let history = byNote[note.id] else { continue }
            do {
                let changed = try reconcile(note: note, history: history, at: folder.appending(path: name),
                                            git: entries[name], database: database)
                result.addedRevisions = result.addedRevisions || changed
            } catch {
                if result.issue == nil { result.issue = "\(name) · \(error.localizedDescription)" }
            }
        }
        return result
    }

    private static func reconcile(note: ReaderPersonalNote, history: [ReaderNoteRevision], at file: URL,
                                  git: GitEntry?, database: ReaderDatabase) throws -> Bool {
        let byID = Dictionary(uniqueKeysWithValues: history.map { ($0.id.uuidString, $0) })
        var coordinationError: NSError?
        var result: Swift.Result<Bool, Error> = .success(false)
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &coordinationError) { url in
            result = Swift.Result {
                let bytes = try readFile(url, limit: ReaderNoteRevision.maximumBodyBytes)
                var pendingWrite: ReaderNoteRevision?
                let added = try database.transaction {
                    guard try database.notePhase(note.id) == .active else { return false }
                    var state = try database.markdownFileState(note.id)
                    if let pending = state.pending.flatMap({ byID[$0] }), bytes == pending.source {
                        state = FileState(revision: pending.id.uuidString)
                        try database.saveMarkdownFileState(state, for: note.id)
                    }
                    var baseline = state.revision.flatMap { byID[$0] }
                    if let bytes, baseline == nil {
                        let matching = [note.current] + history.sorted { $0.modifiedAt > $1.modifiedAt }
                        guard let known = matching.first(where: { $0.source == bytes }) else {
                            throw WorkspaceError.unmanagedFile
                        }
                        baseline = known
                        state = FileState(revision: known.id.uuidString)
                        try database.saveMarkdownFileState(state, for: note.id)
                    }
                    if let bytes, let baseline, baseline.source != bytes {
                        return try ingest(bytes, parent: baseline, git: git, database: database)
                    }
                    // Leave the external branch in place while a conflict is unresolved.
                    let desired = note.versions.count == 1 ? note.current : (baseline ?? note.current)
                    if bytes != desired.source {
                        state.pending = desired.id.uuidString
                        try database.saveMarkdownFileState(state, for: note.id)
                        pendingWrite = desired
                    } else if let bytes, let commit = git?.commit(matching: bytes), commit != desired.gitCommit,
                              note.versions.contains(where: { $0.id == desired.id }),
                              !history.contains(where: { $0.gitCommit == commit && $0.source == bytes }) {
                        return try ingest(bytes, parent: desired, git: git, database: database)
                    } else if state.revision != desired.id.uuidString || state.pending != nil {
                        try database.saveMarkdownFileState(.init(revision: desired.id.uuidString), for: note.id)
                    }
                    return false
                }
                if let pendingWrite, try readFile(url, limit: ReaderNoteRevision.maximumBodyBytes) == bytes {
                    try pendingWrite.source.write(to: url, options: .atomic)
                    try database.transaction {
                        try database.saveMarkdownFileState(.init(revision: pendingWrite.id.uuidString), for: note.id)
                    }
                }
                return added
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    private static func ingest(_ source: Data, parent: ReaderNoteRevision, git: GitEntry?,
                               database: ReaderDatabase) throws -> Bool {
        guard String(data: source, encoding: .utf8) != nil else { throw WorkspaceError.invalidFile }
        let revision = try ReaderNoteRevision(noteID: parent.noteID, parents: [parent], title: parent.title,
                                              source: source, gitCommit: git?.commit(matching: source))
        try database.savePayload(revision.encodedForStorage(), kind: .noteRevision, id: revision.id.uuidString)
        try database.saveMarkdownFileState(.init(revision: revision.id.uuidString), for: parent.noteID)
        return true
    }

    private static func readFile(_ url: URL, limit: Int) throws -> Data? {
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) <= limit
            else { throw WorkspaceError.invalidFile }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var bytes = Data()
            while bytes.count <= limit {
                guard let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)),
                      !chunk.isEmpty else { return bytes }
                bytes.append(chunk)
            }
            throw WorkspaceError.invalidFile
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }
}
