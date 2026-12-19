import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

struct ReaderBackupRecord: Codable, Sendable {
    struct Key: Hashable, Sendable {
        let kind: ReaderRecordKind
        let id: String
    }

    let kind: ReaderRecordKind
    let id: String
    let payload: Data
    var annotationVersion: String?
    var annotationDeleted: Bool?

    var key: Key { .init(kind: kind, id: id) }

    func scope() throws -> ReaderBookGeneration? {
        try ReaderPendingChange(kind: kind, id: id, version: "backup", payload: payload).scope()
    }

    func noteOrganizationOwner() throws -> (noteID: UUID, tagID: UUID?)? {
        let decoder = JSONDecoder()
        switch kind {
        case .notePlacement: return (try decoder.decode(ReaderNotePlacement.self, from: payload).noteID, nil)
        case .notePin: return (try decoder.decode(ReaderNotePin.self, from: payload).noteID, nil)
        case .noteAttachment: return (try decoder.decode(ReaderNoteAttachment.self, from: payload).noteID, nil)
        case .noteTagLink:
            let link = try decoder.decode(ReaderNoteTagLink.self, from: payload)
            return (link.noteID, link.tagID)
        default: return nil
        }
    }
}

struct ReaderBackupCatalog: Sendable {
    let records: [ReaderBackupRecord]
    let books: [ReaderBook]
    let editions: [ReaderDerivedEPUB]
    let revisions: [ReaderPDFRevision]
    let attachments: [ReaderNoteAttachment]
    let files: [ReaderFileIdentity]
    let labels: [String: String]

    func scopes(for file: ReaderFileIdentity) -> [ReaderBookGeneration] {
        books.filter { ReaderFileIdentity($0) == file }.map(\.generation)
            + editions.filter { $0.file == file }.map(\.generation)
            + revisions.filter { $0.file == file }.map {
                ReaderBookGeneration(bookID: $0.bookID, number: $0.libraryGeneration ?? 0)
            }
    }

    init(records: [ReaderBackupRecord]) throws {
        let decoder = JSONDecoder()
        var books: [ReaderBook] = []
        var revisions: [ReaderPDFRevision] = []
        var attachments: [ReaderNoteAttachment] = []
        var attachmentReferences: [ReaderNoteAttachmentReference] = []
        var editions: [ReaderDerivedEPUB] = []
        var collections = Set<String>()
        var membership: [ReaderCollectionEntry] = []
        var scopes = Set<ReaderBookGeneration>()
        var aiNotes = Set<UUID>()
        var notes = Set<UUID>()
        var retiredNotes = Set<UUID>()
        var retirementOwners = Set<UUID>()
        var organizedNotes = Set<UUID>()
        var tags = Set<String>()
        var linkedTags = Set<String>()
        var fileSizes: [String: Int64] = [:]
        var labels: [String: String] = [:]
        var keys = Set<ReaderBackupRecord.Key>()
        for record in records {
            try Task.checkCancellation()
            guard keys.insert(record.key).inserted else { throw ReaderBackupError.invalidArchive }
            do {
                guard record.annotationVersion.map({ !$0.isEmpty && $0.utf8.count <= 100 }) ?? true,
                      record.annotationVersion == nil || record.kind == .pdfMark,
                      record.annotationDeleted != true || (record.kind == .pdfMark && record.annotationVersion != nil)
                else { throw ReaderBackupError.invalidArchive }
                try ReaderCloudMerge.decode(.init(kind: record.kind, id: record.id, version: "backup",
                                                  payload: record.annotationDeleted == true ? nil : record.payload))
                if let scope = try record.scope() {
                    guard scope.isValid else { throw ReaderBackupError.invalidArchive }
                    scopes.insert(scope)
                }
            } catch { throw ReaderBackupError.invalidArchive }
            switch record.kind {
            case .bookClosure:
                throw ReaderBackupError.invalidArchive
            case .book:
                let book = try decoder.decode(ReaderBook.self, from: record.payload)
                books.append(book)
                fileSizes[book.id] = book.bytes
                labels[book.id] = book.title
            case .epubRevision:
                editions.append(try decoder.decode(ReaderDerivedEPUB.self, from: record.payload))
            case .pdfRevision:
                revisions.append(try decoder.decode(ReaderPDFRevision.self, from: record.payload))
            case .collection:
                collections.insert(record.id)
            case .membership:
                membership.append(try decoder.decode(ReaderCollectionEntry.self, from: record.payload))
            case .aiTurn, .aiClosure:
                let source = try ReaderPendingChange(kind: record.kind, id: record.id, version: "backup",
                                                     payload: record.payload).aiHistorySource()
                if case .note(let id) = source { aiNotes.insert(id) }
            case .noteTag:
                tags.insert(record.id)
            case .notePlacement, .noteTagLink, .notePin:
                if let owner = try record.noteOrganizationOwner() {
                    organizedNotes.insert(owner.noteID)
                    if let tagID = owner.tagID { linkedTags.insert(tagID.uuidString) }
                }
            case .noteRevision:
                let revision = try decoder.decode(ReaderNoteRevision.self, from: record.payload)
                notes.insert(revision.noteID)
                attachmentReferences.append(contentsOf: ReaderNoteAttachmentReference.read(revision.markdown))
            case .noteAttachment:
                let attachment = try decoder.decode(ReaderNoteAttachment.self, from: record.payload)
                organizedNotes.insert(attachment.noteID)
                attachments.append(attachment)
            case .noteLifecycle:
                let state = try decoder.decode(ReaderNoteLifecycle.self, from: record.payload)
                if state.phase == .retired { retiredNotes.insert(state.noteID) }
            case .noteRevisionRetirement:
                retirementOwners.insert(try decoder.decode(ReaderRetiredNoteRevision.self, from: record.payload).noteID)
            case .bookmark, .pdfMark, .textMark, .noteGitCommit, .notebook:
                break
            }
        }
        let booksByID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        let revisionsByID = Dictionary(uniqueKeysWithValues: revisions.map { ($0.id, $0) })
        guard scopes.isSubset(of: Set(books.map(\.generation))),
              aiNotes.isSubset(of: notes), organizedNotes.isSubset(of: notes.union(retiredNotes)),
              retirementOwners.isSubset(of: retiredNotes), linkedTags.isSubset(of: tags),
              membership.allSatisfy({ collections.contains($0.collectionID) })
        else { throw ReaderBackupError.invalidArchive }
        let editionsByID = Dictionary(uniqueKeysWithValues: editions.map { ($0.id, $0) })
        for edition in editions {
            guard let book = booksByID[edition.bookID], book.format == .azw3, book.generation == edition.generation,
                  fileSizes[edition.file.fingerprint].map({ $0 == edition.file.bytes }) ?? true
            else { throw ReaderBackupError.invalidArchive }
            fileSizes[edition.file.fingerprint] = edition.file.bytes
            labels[edition.file.fingerprint] = "\(book.title) — \(edition.converter)"
        }
        let attachmentsByID = Dictionary(uniqueKeysWithValues: attachments.map { ($0.id, $0) })
        var missing: [String] = attachmentReferences.compactMap { reference in
            if let attachment = attachmentsByID[reference.id], reference.matches(attachment) { return nil }
            return reference.filename
        }
        for attachment in attachments {
            let file = attachment.file
            guard fileSizes[file.fingerprint].map({ $0 == file.bytes }) ?? true else { throw ReaderBackupError.invalidArchive }
            fileSizes[file.fingerprint] = file.bytes
            if labels[file.fingerprint] == nil { labels[file.fingerprint] = attachment.name }
        }
        for book in books {
            if let id = book.epubRevisionID, editionsByID[id]?.generation != book.generation {
                missing.append("\(book.title) — \(id)")
            }
            if let id = book.pdfRevisionID, revisionsByID[id]?.bookID != book.id {
                missing.append("\(book.title) — \(id)")
            }
        }
        for revision in revisions {
            guard let book = booksByID[revision.bookID], book.format == .pdf,
                  fileSizes[revision.file.fingerprint].map({ $0 == revision.file.bytes }) ?? true
            else { throw ReaderBackupError.invalidArchive }
            if let parent = revision.parentID, revisionsByID[parent]?.bookID != book.id {
                missing.append("\(book.title) — \(parent)")
            }
            fileSizes[revision.file.fingerprint] = revision.file.bytes
            if labels[revision.file.fingerprint] == nil {
                labels[revision.file.fingerprint] = "\(book.title) — \(revision.id)"
            }
        }
        guard missing.isEmpty else { throw ReaderBackupError.unavailableFiles(Array(Set(missing)).sorted()) }
        self.records = records
        self.books = books
        self.editions = editions
        self.revisions = revisions
        self.attachments = attachments
        self.labels = labels
        files = fileSizes.sorted(by: { $0.key < $1.key }).map { .init(fingerprint: $0.key, bytes: $0.value) }
    }

    func restoring(generations: [String: Int]) throws -> Self {
        guard !generations.isEmpty else { return self }
        let pdfScopes = Set(books.lazy.filter { $0.format == .pdf }.map(\.generation))
        let revisionIDs = Dictionary(records.lazy.filter { $0.kind.isFileRevision }.map {
            (ReaderBackupRecord.Key(kind: $0.kind, id: $0.id.lowercased()), $0.id)
        }, uniquingKeysWith: min)
        let remapped = try records.map { record in
            try Task.checkCancellation()
            guard let scope = try record.scope(), let generation = generations[scope.bookID] else { return record }
            let destination = ReaderBookGeneration(bookID: scope.bookID, number: generation)
            if record.kind.isAIHistory {
                let revisionKind: ReaderRecordKind = pdfScopes.contains(scope) ? .pdfRevision : .epubRevision
                func mappedSource(_ source: ReaderAIConversationSource) -> ReaderAIConversationSource {
                    guard case .book(_, let revision) = source else { return source }
                    let oldID = revision.flatMap { revisionIDs[.init(kind: revisionKind, id: $0)] }
                    return .book(destination, revision: (oldID ?? revision).map {
                        Self.restoredID($0, kind: revisionKind, into: destination).lowercased()
                    })
                }
                if record.kind == .aiTurn {
                    var turn = try JSONDecoder().decode(ReaderAIRecordedTurn.self, from: record.payload)
                    turn.source = mappedSource(turn.source)
                    return .init(kind: record.kind, id: turn.recordID, payload: try JSONEncoder().encode(turn))
                } else {
                    var closure = try JSONDecoder().decode(ReaderAIConversationClosure.self, from: record.payload)
                    closure.source = mappedSource(closure.source)
                    return .init(kind: record.kind, id: closure.recordID, payload: try JSONEncoder().encode(closure))
                }
            }
            // Keep unknown fields, including location selectors authored by newer readers.
            guard var fields = try JSONSerialization.jsonObject(with: record.payload) as? [String: Any]
            else { throw ReaderBackupError.invalidArchive }
            fields["libraryGeneration"] = generation > 0 ? generation : nil
            let id: String
            switch record.kind {
            case .book:
                id = record.id
                try Self.rememberRestoredSource(.init(generation: scope.number, revision: nil), in: &fields)
                if let edition = fields["preferredEditionID"] as? String, edition != id {
                    fields["preferredEditionID"] = Self.restoredID(edition, kind: .epubRevision, into: destination)
                }
                if let revision = fields["pdfRevisionID"] as? String {
                    fields["pdfRevisionID"] = Self.restoredID(revision, kind: .pdfRevision, into: destination)
                }
            case .membership:
                var entry = try JSONDecoder().decode(ReaderCollectionEntry.self, from: record.payload)
                entry.libraryGeneration = generation > 0 ? generation : nil
                id = entry.id
            case .pdfRevision, .epubRevision, .bookmark, .pdfMark, .textMark:
                if record.kind == .pdfMark, let origin = fields["nativeOriginID"] as? String {
                    id = ReaderPDFMark.nativeID(origin, for: destination)
                } else {
                    id = Self.restoredID(record.id, kind: record.kind, into: destination)
                }
                fields["id"] = id
                if record.kind.isFileRevision {
                    try Self.rememberRestoredSource(.init(generation: scope.number, revision: record.id.lowercased()), in: &fields)
                }
                if record.kind == .pdfRevision, let parent = fields["parentID"] as? String {
                    fields["parentID"] = Self.restoredID(parent, kind: .pdfRevision, into: destination)
                }
                if record.kind == .pdfRevision, fields["embeddedAnnotations"] != nil {
                    let revision = try JSONDecoder().decode(ReaderPDFRevision.self, from: record.payload)
                    fields["embeddedAnnotations"] = revision.embeddedAnnotations?.map { item -> [String: Any] in
                        let id = item.nativeOriginID.map { ReaderPDFMark.nativeID($0, for: destination) }
                            ?? Self.restoredID(item.id, kind: .pdfMark, into: destination)
                        var result: [String: Any] = ["id": id, "pageID": item.pageID,
                                                     "version": item.version, "embeddedID": item.name]
                        result["nativeOriginID"] = item.nativeOriginID
                        return result
                    }
                }
            case .bookClosure, .collection, .noteRevision, .noteGitCommit, .aiTurn, .aiClosure, .notebook, .notePlacement,
                 .noteTag, .noteTagLink, .notePin, .noteAttachment, .noteLifecycle, .noteRevisionRetirement:
                return record
            }
            let payload = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            return ReaderBackupRecord(kind: record.kind, id: id, payload: payload,
                                      annotationVersion: record.annotationVersion, annotationDeleted: record.annotationDeleted)
        }
        return try Self(records: remapped)
    }

    private static func rememberRestoredSource(_ source: ReaderRestoredBookSource, in fields: inout [String: Any]) throws {
        let key = ReaderRestoredBookSource.field
        var sources = try Set(ReaderRestoredBookSource.read(fields[key]))
        sources.insert(source)
        fields[key] = ReaderRestoredBookSource.fields(sources)
    }

    private static func restoredID(_ original: String, kind: ReaderRecordKind, into scope: ReaderBookGeneration) -> String {
        restoreOperation(original, kind: kind, into: scope).uuidString
    }

    static func restoreOperation(_ original: String, kind: ReaderRecordKind, into scope: ReaderBookGeneration) -> UUID {
        // Stable across retries and devices restoring the same archive into the same generation.
        let key = ["reader-backup-restore", scope.key, kind.rawValue, original].joined(separator: "\u{0}")
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80 // UUID version 8, application-defined.
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

enum ReaderBackupError: LocalizedError {
    case invalidArchive
    case unavailableFiles([String])
    case libraryChanged

    var errorDescription: String? {
        switch self {
        case .invalidArchive:
            String(appLocalized: "The library backup is incomplete, damaged, or unsupported.")
        case .unavailableFiles(let files):
            String(appLocalized: "The backup could not include these files:") + "\n" + files.joined(separator: "\n")
        case .libraryChanged:
            String(appLocalized: "The library changed since this backup was reviewed. Review it again before restoring.")
        }
    }
}

final class ReaderBackupWorkspace: Sendable {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "Reader Backup \(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func file(_ identity: ReaderFileIdentity) -> URL { directory.appending(path: identity.fingerprint) }
}

struct ReaderBackupPackage: Sendable {
    let workspace: ReaderBackupWorkspace
    let url: URL
}

struct ReaderBackupSnapshot: Sendable {
    let catalog: ReaderBackupCatalog
    let workspace: ReaderBackupWorkspace
    let localFiles: Set<String>
    let libraryRoot: URL
}

struct ReaderBackupContents: Sendable {
    let catalog: ReaderBackupCatalog
    let workspace: ReaderBackupWorkspace
}

struct ReaderBackupPreview: Sendable {
    let contents: ReaderBackupContents
    let libraryRoot: URL
    let partition: UUID
    let destinations: [ReaderBookFolder.Location]
    let bindings: [ReaderBackupRecord.Key: String]
    let destinationGenerations: [String: Int]
    let restoredCatalog: ReaderBackupCatalog
    let existing: [ReaderBackupRecord.Key: Data]
    let conflicts: [ReaderBackupRecord]

    var newRecords: Int { restoredCatalog.records.count - existing.count }
}

enum ReaderBackupArchive {
    static let filename = "Synomancer Library.synomancerlibrary"
    static let contentType = UTType(exportedAs: "xyz.vixal.synomancer.library-backup", conformingTo: .data)
    private static let signature = Data("SYNOREADER1\n".utf8)
    private static let manifestLimit = 64 * 1024 * 1024
    private static let blockSize = 1024 * 1024

    static func create(from snapshot: ReaderBackupSnapshot,
                       download: (@Sendable (ReaderFileIdentity, URL) async throws -> Void)? = nil)
        async throws -> ReaderBackupPackage {
        let missing = snapshot.catalog.files.filter { !snapshot.localFiles.contains($0.fingerprint) }
        defer {
            for file in missing { try? FileManager.default.removeItem(at: snapshot.workspace.file(file)) }
        }
        var unavailable: [String] = []
        for file in missing {
            try Task.checkCancellation()
            do {
                guard let download else { throw ReaderFailure.missingBook }
                try await download(file, snapshot.workspace.file(file))
            } catch is CancellationError {
                throw CancellationError()
            } catch ReaderFailure.cloudAccountChanged {
                throw ReaderFailure.cloudAccountChanged
            } catch {
                unavailable.append(snapshot.catalog.labels[file.fingerprint] ?? file.fingerprint)
            }
        }
        guard unavailable.isEmpty else { throw ReaderBackupError.unavailableFiles(unavailable) }
        return try write(snapshot)
    }

    private static func write(_ snapshot: ReaderBackupSnapshot) throws -> ReaderBackupPackage {
        let workspace = try ReaderBackupWorkspace()
        let url = workspace.directory.appending(path: filename)
        let data = try JSONEncoder().encode(snapshot.catalog.records)
        guard data.count <= manifestLimit else { throw ReaderBackupError.invalidArchive }
        let output = try createFile(at: url)
        defer { try? output.close() }
        try output.write(contentsOf: signature)
        let length = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
        try output.write(contentsOf: length)
        try output.write(contentsOf: Data(SHA256.hash(data: data)))
        try output.write(contentsOf: data)
        for file in snapshot.catalog.files {
            let input = try FileHandle(forReadingFrom: snapshot.workspace.file(file))
            defer { try? input.close() }
            do {
                try transfer(file, from: input, to: output)
                guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw ReaderBackupError.invalidArchive }
            } catch ReaderBackupError.invalidArchive {
                throw ReaderBackupError.unavailableFiles([snapshot.catalog.labels[file.fingerprint] ?? file.fingerprint])
            }
        }
        try output.synchronize()
        try output.close()
        return ReaderBackupPackage(workspace: workspace, url: url)
    }

    static func read(_ url: URL) throws -> ReaderBackupContents {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard try readExact(signature.count, from: input) == signature else { throw ReaderBackupError.invalidArchive }
        let length = try readExact(4, from: input).reduce(0) { $0 * 256 + Int($1) }
        guard (1...manifestLimit).contains(length) else { throw ReaderBackupError.invalidArchive }
        let digest = try readExact(SHA256.byteCount, from: input)
        let data = try readExact(length, from: input)
        guard Data(SHA256.hash(data: data)) == digest,
              let records = try? JSONDecoder().decode([ReaderBackupRecord].self, from: data)
        else { throw ReaderBackupError.invalidArchive }
        let catalog = try ReaderBackupCatalog(records: records)
        let workspace = try ReaderBackupWorkspace()
        for file in catalog.files {
            let output = try createFile(at: workspace.file(file))
            defer { try? output.close() }
            try transfer(file, from: input, to: output)
            try output.synchronize()
            try output.close()
        }
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw ReaderBackupError.invalidArchive }
        return ReaderBackupContents(catalog: catalog, workspace: workspace)
    }

    static func publish(_ package: ReaderBackupPackage, to destination: URL) throws {
        let scoped = destination.startAccessingSecurityScopedResource()
        defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
        let manager = FileManager.default
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: directory) }
        let staged = directory.appending(path: filename)
        try manager.copyItem(at: package.url, to: staged)
        let file = try FileHandle(forWritingTo: staged)
        defer { try? file.close() }
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        if rename(staged.path, destination.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func createFile(at url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600])
        else { throw ReaderFailure.storage(String(appLocalized: "Could not create the backup file.")) }
        return try FileHandle(forWritingTo: url)
    }

    private static func readExact(_ count: Int, from input: FileHandle) throws -> Data {
        guard let value = try input.read(upToCount: count), value.count == count
        else { throw ReaderBackupError.invalidArchive }
        return value
    }

    private static func transfer(_ file: ReaderFileIdentity, from input: FileHandle, to output: FileHandle) throws {
        var hash = SHA256()
        var remaining = file.bytes
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try readExact(min(blockSize, Int(remaining)), from: input)
            try output.write(contentsOf: data)
            hash.update(data: data)
            remaining -= Int64(data.count)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.fingerprint
        else { throw ReaderBackupError.invalidArchive }
    }
}
