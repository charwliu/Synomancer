import CloudKit
import CryptoKit
import Foundation
import Synchronization

struct ReaderCloudAssets: Sendable {
    static let zone = CKRecordZone.ID(zoneName: "ReaderFilesV1", ownerName: CKCurrentUserDefaultName)
    let container: CKContainer
    let identity: CKRecord.ID

    private var database: CKDatabase { container.privateCloudDatabase }

    var journal: ReaderCloudAssetJournal {
        ReaderCloudAssetJournal(catalogZone: ReaderCloudSession.catalogZone, fileZone: Self.zone,
            records: ReaderCloudRecordAccess(fetch: { id, fields in
                try await existing(id, fields: fields)
            }, save: { saving, deleting in
                try await saveAtomically(saving, deleting: deleting)
            }, delete: { ids in
                try await deleteFiles(ids)
            }))
    }

    func validateAccount() async throws {
        try Task.checkCancellation()
        guard try await container.userRecordID() == identity else { throw ReaderFailure.cloudAccountChanged }
        try Task.checkCancellation()
    }

    var transfer: ReaderCloudAssetTransfer { .init(journal: journal) }

    private func existing(_ id: CKRecord.ID, fields: [String]?) async throws -> CKRecord? {
        try await validateAccount()
        let fetched = try await database.records(for: [id], desiredKeys: fields)
        guard let result = fetched[id] else { throw ReaderFailure.invalidCloudData }
        do { return try result.get() }
        catch let error as CKError where error.code == .unknownItem { return nil }
    }

    private func saveAtomically(_ records: [CKRecord], deleting ids: [CKRecord.ID]) async throws
        -> [CKRecord.ID: CKRecord] {
        try await validateAccount()
        let result: (saveResults: [CKRecord.ID: Result<CKRecord, any Error>],
                     deleteResults: [CKRecord.ID: Result<Void, any Error>])
        do {
            result = try await database.modifyRecords(saving: records, deleting: ids,
                                                       savePolicy: .ifServerRecordUnchanged, atomically: true)
        } catch let error as CKError {
            if let partial = error.partialErrorsByItemID {
                let entries = partial.compactMap { item -> (CKRecord.ID, any Error)? in
                    guard let id = item.key as? CKRecord.ID else { return nil }
                    return (id, item.value)
                }
                let conflict = entries.first { ($0.1 as? CKError)?.code == .serverRecordChanged }
                if let relevant = conflict ?? entries.first(where: { ($0.1 as? CKError)?.code != .batchRequestFailed }) {
                    throw writeError(relevant.1, id: relevant.0)
                }
            }
            if error.code == .serverRecordChanged, let server = error.serverRecord {
                throw ReaderCloudWriteConflict(id: server.recordID, server: server)
            }
            throw error
        }
        var saved: [CKRecord.ID: CKRecord] = [:]
        let failures = result.saveResults.compactMap { id, value -> (CKRecord.ID, any Error)? in
            if case .failure(let error) = value { return (id, error) }
            return nil
        } + result.deleteResults.compactMap { id, value -> (CKRecord.ID, any Error)? in
            if case .failure(let error) = value { return (id, error) }
            return nil
        }
        let conflict = failures.first { ($0.1 as? CKError)?.code == .serverRecordChanged }
        if let relevant = conflict ?? failures.first(where: { ($0.1 as? CKError)?.code != .batchRequestFailed })
            ?? failures.first {
            throw writeError(relevant.1, id: relevant.0)
        }
        for record in records {
            guard let result = result.saveResults[record.recordID] else { throw ReaderFailure.invalidCloudData }
            saved[record.recordID] = try result.get()
        }
        for id in ids {
            guard let result = result.deleteResults[id] else { throw ReaderFailure.invalidCloudData }
            try result.get()
        }
        return saved
    }

    private func writeError(_ error: any Error, id: CKRecord.ID) -> any Error {
        guard let error = error as? CKError, error.code == .serverRecordChanged else { return error }
        return ReaderCloudWriteConflict(id: id, server: error.serverRecord)
    }

    private func deleteFiles(_ ids: [CKRecord.ID]) async throws {
        try await validateAccount()
        let results: [CKRecord.ID: Result<Void, any Error>]
        do {
            results = try await database.modifyRecords(saving: [], deleting: ids, atomically: false).deleteResults
        } catch let error as CKError where error.code == .partialFailure {
            if let partial = error.partialErrorsByItemID, !partial.isEmpty,
               partial.values.allSatisfy({ ($0 as? CKError)?.code == .unknownItem }) { return }
            throw error
        }
        for id in ids {
            guard let result = results[id] else { throw ReaderFailure.invalidCloudData }
            do { try result.get() }
            catch let error as CKError where error.code == .unknownItem {}
        }
    }

}

struct ReaderCloudDownloadCache: Sendable {
    static let directoryName = "Cloud Downloads"
    private static let active = Mutex<Set<URL>>([])

    let directory: URL

    static func bookDirectory(in root: URL, scope: ReaderBookGeneration) -> URL {
        bookDirectory(in: root, originalStem: scope.originalFilenameStem)
    }

    static func bookDirectory(in root: URL, originalStem: String) -> URL {
        root.appending(path: directoryName, directoryHint: .isDirectory)
            .appending(path: originalStem, directoryHint: .isDirectory)
    }

    static func noteAttachment(in root: URL, attachment: ReaderNoteAttachment) -> Self {
        let directory = root.appending(path: directoryName, directoryHint: .isDirectory)
            .appending(path: "note-attachment.\(attachment.id.uuidString).\(attachment.file.fingerprint)", directoryHint: .isDirectory)
        return Self(directory: directory)
    }

    var payload: URL { directory.appending(path: "Payload") }
    private var checkpoint: URL { directory.appending(path: "VerifiedChunks.json") }

    func claim() -> Bool { Self.active.withLock { $0.insert(directory).inserted } }

    func release() {
        Self.active.withLock { _ = $0.remove(directory) }
    }

    func openPayload() throws -> FileHandle {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var excludedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excludedDirectory.setResourceValues(values)
        if !files.fileExists(atPath: payload.path) {
            try Data().write(to: payload, options: .withoutOverwriting)
        }
        return try FileHandle(forUpdating: payload)
    }

    func verifiedChunks(maximum: Int) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: checkpoint) else { return [] }
        defer { try? handle.close() }
        let limit = maximum * 70 + 4
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let digests = try? JSONDecoder().decode([String].self, from: data),
              digests.count <= maximum, digests.allSatisfy(ReaderCloudMerge.isFingerprint) else { return [] }
        return digests
    }

    func saveVerifiedChunks(_ digests: [String]) throws {
        try JSONEncoder().encode(digests).write(to: checkpoint, options: .atomic)
    }

    func discard() {
        try? FileManager.default.removeItem(at: directory)
    }
}

struct ReaderCloudAssetTransfer: Sendable {
    enum DownloadSource: String, Sendable { case scoped, legacy }

    private enum NoteStorage: Equatable { case original, retained }
    private struct NoteGate {
        let record: CKRecord
        let closed: Bool
        let cleanupPending: Bool

        var storage: NoteStorage { closed ? .retained : .original }
    }
    private struct NoteStorageMoved: Error {}

    private static let chunkSize = ReaderCloudAssetJournal.chunkSize
    let journal: ReaderCloudAssetJournal

    func ensureFile(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration, source: URL,
                    betweenChunks: (@Sendable () async throws -> Void)? = nil) async throws {
        try validate(file)
        try await journal.ensureReadable(scope)
        let id = journal.fileRecordID(file, scope: scope, suffix: "manifest")
        if try await hasManifest(file, id: id) { return }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        try await writeScopedFile(file, for: scope, from: handle, betweenChunks: betweenChunks)
    }

    func migrateLegacyFile(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration) async throws {
        try validate(file)
        guard scope.number == 0 else { throw ReaderFailure.invalidCloudData }
        try await journal.ensureReadable(scope)
        let id = journal.fileRecordID(file, scope: scope, suffix: "manifest")
        if try await hasManifest(file, id: id) { return }
        guard try await hasManifest(file, id: legacyRecordID(file, suffix: "manifest"))
        else { throw ReaderFailure.cloudFileNotReady }
        try await withVerifiedFile(file, for: scope, source: .legacy, cache: nil) { url in
            try await ensureFile(file, for: scope, source: url)
        }
    }

    private func writeScopedFile(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration, from handle: FileHandle,
                                 betweenChunks: (@Sendable () async throws -> Void)?) async throws {
        try await journal.register(file, for: scope)
        try await writeFile(file, from: handle, recordID: { journal.fileRecordID(file, scope: scope, suffix: $0) },
                            save: { try await journal.saveFileRecord($0, for: scope) },
                            betweenChunks: betweenChunks, beforeManifest: { try await journal.ensureReadable(scope) })
    }

    func ensureNoteAttachment(_ attachment: ReaderNoteAttachment, source: URL?,
                              betweenChunks: (@Sendable () async throws -> Void)? = nil) async throws {
        func ensure(in storage: NoteStorage) async throws {
            if try await hasNoteAttachmentManifest(attachment, in: storage) { return }
            guard let source else { throw ReaderFailure.cloudFileNotReady }
            try await writeNoteAttachment(attachment, in: storage, from: source, betweenChunks: betweenChunks)
        }
        do { try await ensure(in: noteGate(attachment).storage) }
        catch is NoteStorageMoved { try await ensure(in: .retained) }
    }

    private func writeNoteAttachment(_ attachment: ReaderNoteAttachment, in storage: NoteStorage, from source: URL,
                                     betweenChunks: (@Sendable () async throws -> Void)?) async throws {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        try await writeFile(attachment.file, from: handle,
                            recordID: { noteRecordID(attachment, in: storage, suffix: $0) },
                            save: { record in
            if storage == .retained { return try await saveNoteFileRecord(record) }
            return try await withNoteGate(attachment) { gate in
                guard !gate.closed else { throw NoteStorageMoved() }
                gate.record["stamp"] = UUID().uuidString
                return try await saveNoteFileRecord(record, alongside: [gate.record])
            }
        }, betweenChunks: betweenChunks)
    }

    private func saveNoteFileRecord(_ record: CKRecord, alongside records: [CKRecord] = []) async throws -> CKRecord {
        do {
            guard let saved = try await journal.records.save(records + [record], [])[record.recordID]
            else { throw ReaderFailure.invalidCloudData }
            return saved
        } catch let conflict as ReaderCloudWriteConflict where conflict.id == record.recordID {
            if let saved = try await journal.records.fetch(record.recordID, ["fingerprint", "length", "parts"]) {
                return saved
            }
            throw conflict
        }
    }

    private func noteRecordID(_ attachment: ReaderNoteAttachment, in storage: NoteStorage = .original,
                              suffix: String) -> CKRecord.ID {
        let prefix = switch storage {
        case .original: "note-attachment.\(attachment.id.uuidString)"
        case .retained: "retained-note-content"
        }
        return .init(recordName: "\(prefix).\(attachment.file.fingerprint).\(suffix)", zoneID: journal.fileZone)
    }

    private func noteGate(_ attachment: ReaderNoteAttachment) async throws -> NoteGate {
        guard attachment.isValid else { throw ReaderFailure.invalidCloudData }
        let id = noteRecordID(attachment, suffix: "gate")
        if let record = try await journal.records.fetch(id, nil) {
            let pending = record["head"] as? String
            guard record.recordType == ReaderCloudAssetJournal.gateType, let closed = record["closed"] as? NSNumber,
                  record["head"] == nil || (closed.boolValue && pending == attachment.file.fingerprint)
            else { throw ReaderFailure.invalidCloudData }
            return .init(record: record, closed: closed.boolValue, cleanupPending: pending != nil)
        }
        let record = CKRecord(recordType: ReaderCloudAssetJournal.gateType, recordID: id)
        record["closed"] = false as NSNumber
        return .init(record: record, closed: false, cleanupPending: false)
    }

    private func withNoteGate<T>(_ attachment: ReaderNoteAttachment, _ update: (NoteGate) async throws -> T) async throws -> T {
        let id = noteRecordID(attachment, suffix: "gate")
        for attempt in 0...8 {
            try Task.checkCancellation()
            do { return try await update(noteGate(attachment)) }
            catch let conflict as ReaderCloudWriteConflict where conflict.id == id && attempt < 8 {}
        }
        throw ReaderCloudWriteConflict(id: id, server: nil)
    }

    private func writeFile(_ file: ReaderFileIdentity, from handle: FileHandle, recordID: (String) -> CKRecord.ID,
                           save: (CKRecord) async throws -> CKRecord, betweenChunks: (@Sendable () async throws -> Void)?,
                           beforeManifest: () async throws -> Void = {}) async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var aggregate = SHA256()
        for index in 0..<parts(file) {
            try Task.checkCancellation()
            if index > 0 { try await betweenChunks?() }
            let length = expectedLength(file, index: index)
            let bytes = try handle.read(upToCount: length) ?? Data()
            guard bytes.count == length else { throw ReaderFailure.invalidCloudData }
            aggregate.update(data: bytes)
            let fingerprint = hex(SHA256.hash(data: bytes))
            let id = recordID(String(index))
            if let available = try await journal.records.fetch(id, ["fingerprint", "length"]) {
                try checkChunk(available, length: length, fingerprint: fingerprint)
                continue
            }
            try bytes.write(to: temporary, options: .atomic)
            let record = CKRecord(recordType: "ReaderFileChunkV1", recordID: id)
            record["length"] = length as NSNumber
            record["fingerprint"] = fingerprint
            record["asset"] = CKAsset(fileURL: temporary)
            let saved = try await save(record)
            try checkChunk(saved, length: length, fingerprint: fingerprint)
        }
        guard hex(aggregate.finalize()) == file.fingerprint,
              (try handle.read(upToCount: 1) ?? Data()).isEmpty else { throw ReaderFailure.invalidCloudData }
        try await beforeManifest()
        let manifestID = recordID("manifest")
        let manifest = CKRecord(recordType: "ReaderFileManifestV1", recordID: manifestID)
        manifest["fingerprint"] = file.fingerprint
        manifest["length"] = file.bytes as NSNumber
        manifest["parts"] = parts(file) as NSNumber
        try checkManifest(try await save(manifest), file)
    }

    func download(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration, to destination: URL,
                  cacheDirectory: URL? = nil) async throws -> DownloadSource {
        try await withDownloadedFile(file, for: scope, cacheDirectory: cacheDirectory) { url, source in
            try Self.publishCopy(from: url, to: destination)
            return source
        }
    }

    func withDownloadedFile<Result: Sendable>(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration,
                                               cacheDirectory: URL?,
                                               use: @Sendable (URL, DownloadSource) async throws -> Result) async throws -> Result {
        try validate(file)
        try await journal.ensureReadable(scope)
        let scopedID = journal.fileRecordID(file, scope: scope, suffix: "manifest")
        let source: DownloadSource
        if try await hasManifest(file, id: scopedID) {
            source = .scoped
        } else if scope.number == 0, try await hasManifest(file, id: legacyRecordID(file, suffix: "manifest")) {
            source = .legacy
        } else {
            throw ReaderFailure.cloudFileNotReady
        }
        let cache = cacheDirectory.map { directory in
            ReaderCloudDownloadCache(directory: directory.appending(
                path: "\(file.fingerprint).\(source.rawValue)", directoryHint: .isDirectory
            ))
        }
        return try await withVerifiedFile(file, for: scope, source: source, cache: cache) { url in
            try await use(url, source)
        }
    }

    private func withVerifiedFile<Result: Sendable>(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration,
                                                    source: DownloadSource, cache: ReaderCloudDownloadCache?,
                                                    use: @Sendable (URL) async throws -> Result) async throws -> Result {
        try await withVerifiedFile(file, cache: cache,
                                   recordID: { suffix in source == .legacy ? legacyRecordID(file, suffix: suffix)
                                       : journal.fileRecordID(file, scope: scope, suffix: suffix) },
                                   confirm: { try await journal.ensureReadable(scope) }, use: use)
    }

    func withDownloadedNoteAttachment<Result: Sendable>(_ attachment: ReaderNoteAttachment, cache: ReaderCloudDownloadCache,
                                                         use: @Sendable (URL) async throws -> Result) async throws -> Result {
        let publishing = Mutex(false)
        func download(from storage: NoteStorage) async throws -> Result {
            guard try await hasNoteAttachmentManifest(attachment, in: storage) else { throw ReaderFailure.cloudFileNotReady }
            return try await withVerifiedFile(attachment.file, cache: cache,
                recordID: { noteRecordID(attachment, in: storage, suffix: $0) }) { url in
                publishing.withLock { $0 = true }
                return try await use(url)
            }
        }

        let storage = try await noteGate(attachment).storage
        do { return try await download(from: storage) }
        catch ReaderFailure.cloudFileNotReady where storage == .original && !publishing.withLock({ $0 }) {
            guard try await noteGate(attachment).closed else { throw ReaderFailure.cloudFileNotReady }
            return try await download(from: .retained)
        }
    }

    static func publishCopy(from source: URL, to destination: URL) throws {
        let files = FileManager.default
        let temporary = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).download")
        defer { try? files.removeItem(at: temporary) }
        try Task.checkCancellation()
        try files.copyItem(at: source, to: temporary)
        try Task.checkCancellation()
        try files.moveItem(at: temporary, to: destination)
    }

    func hasNoteAttachmentManifest(_ attachment: ReaderNoteAttachment) async throws -> Bool {
        try await hasNoteAttachmentManifest(attachment, in: noteGate(attachment).storage)
    }

    private func hasNoteAttachmentManifest(_ attachment: ReaderNoteAttachment, in storage: NoteStorage) async throws -> Bool {
        try await hasManifest(attachment.file, id: noteRecordID(attachment, in: storage, suffix: "manifest"))
    }

    func verifyNoteAttachmentRecovery(_ attachment: ReaderNoteAttachment,
                                      repairMissingFrom: (@Sendable () async throws -> URL?)? = nil,
                                      betweenChunks: (@Sendable () async throws -> Void)? = nil) async throws {
        do {
            let storage = try await noteGate(attachment).storage
            try await verifyNoteAttachment(attachment, in: storage, betweenChunks: betweenChunks)
        } catch ReaderFailure.cloudFileNotReady {
            let storage = try await noteGate(attachment).storage
            if storage == .retained {
                do {
                    try await verifyNoteAttachment(attachment, in: storage, betweenChunks: betweenChunks)
                    return
                } catch ReaderFailure.cloudFileNotReady {}
            }
            guard let source = try await repairMissingFrom?() else { throw ReaderFailure.cloudFileNotReady }
            // Reuse the existing attachment IDs and verify the server copy again after repair.
            do { try await writeNoteAttachment(attachment, in: storage, from: source, betweenChunks: betweenChunks) }
            catch is NoteStorageMoved {}
            try await verifyNoteAttachment(attachment, in: noteGate(attachment).storage, betweenChunks: betweenChunks)
        }
    }

    private func verifyNoteAttachment(_ attachment: ReaderNoteAttachment, in storage: NoteStorage,
                                      betweenChunks: (@Sendable () async throws -> Void)?) async throws {
        try Task.checkCancellation()
        guard try await hasNoteAttachmentManifest(attachment, in: storage) else { throw ReaderFailure.cloudFileNotReady }
        let file = attachment.file
        var aggregate = SHA256()
        for index in 0..<parts(file) {
            if index > 0 { try await betweenChunks?() }
            try Task.checkCancellation()
            let id = noteRecordID(attachment, in: storage, suffix: String(index))
            let chunk = try await verifiedChunk(id: id, length: expectedLength(file, index: index))
            aggregate.update(data: chunk.bytes)
        }
        try Task.checkCancellation()
        guard hex(aggregate.finalize()) == file.fingerprint else { throw ReaderFailure.invalidCloudData }
    }

    func reclaimNoteAttachment(_ attachment: ReaderNoteAttachment,
                               stillUnreferenced: @Sendable () async throws -> Bool,
                               betweenChunks: (@Sendable () async throws -> Void)? = nil) async throws {
        let initial = try await noteGate(attachment)
        if initial.closed && !initial.cleanupPending { return }
        if !initial.closed, try await !hasNoteAttachmentManifest(attachment, in: .retained) {
            guard try await hasNoteAttachmentManifest(attachment, in: .original) else {
                throw ReaderFailure.cloudFileNotReady
            }
            do {
                try await withVerifiedFile(attachment.file, cache: nil, recordID: { noteRecordID(attachment, suffix: $0) }) { url in
                    try await writeNoteAttachment(attachment, in: .retained, from: url, betweenChunks: betweenChunks)
                }
            } catch ReaderFailure.cloudFileNotReady {
                guard try await noteGate(attachment).closed else { throw ReaderFailure.cloudFileNotReady }
            }
        }
        try await verifyNoteAttachment(attachment, in: .retained, betweenChunks: betweenChunks)
        guard try await stillUnreferenced() else { return }
        try await withNoteGate(attachment) { gate in
            guard !gate.closed else { return }
            gate.record["closed"] = true as NSNumber
            gate.record["head"] = attachment.file.fingerprint
            gate.record["stamp"] = UUID().uuidString
            _ = try await journal.records.save([gate.record], [])
        }
        // The retained file is now authoritative and original writers are fenced.
        let chunks = parts(attachment.file)
        for start in stride(from: 0, to: chunks, by: 40) {
            guard try await stillUnreferenced() else { return }
            try Task.checkCancellation()
            let ids = (start..<min(chunks, start + 40)).map { noteRecordID(attachment, suffix: String($0)) }
            try await journal.records.delete(ids)
        }
        // Keep the original manifest to prevent older uploaders from starting a new upload.
        try await withNoteGate(attachment) { gate in
            guard gate.closed && gate.cleanupPending else { return }
            gate.record["head"] = nil
            gate.record["stamp"] = UUID().uuidString
            _ = try await journal.records.save([gate.record], [])
        }
    }

    private func withVerifiedFile<Result: Sendable>(_ file: ReaderFileIdentity, cache: ReaderCloudDownloadCache?,
                                                    recordID: (String) -> CKRecord.ID,
                                                    confirm: () async throws -> Void = {},
                                                    use: @Sendable (URL) async throws -> Result) async throws -> Result {
        let claimed = cache.flatMap { $0.claim() ? $0 : nil }
        let staging = claimed?.payload ?? FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            if let claimed { claimed.release() }
            else { try? FileManager.default.removeItem(at: staging) }
        }
        do {
            var result = try await assemble(file, at: staging, cache: claimed, resume: true, recordID: recordID)
            if !result.verified, result.resumed {
                // A matching checkpoint cannot replace the authoritative full-file digest.
                result = try await assemble(file, at: staging, cache: claimed, resume: false, recordID: recordID)
            }
            guard result.verified else {
                claimed?.discard()
                throw ReaderFailure.invalidCloudData
            }
            try await confirm()
            try Task.checkCancellation()
            // Keep the verified payload intact until the caller has published its own copy.
            let installed = try await use(staging)
            claimed?.discard()
            return installed
        } catch ReaderFailure.cloudBookGenerationClosed {
            claimed?.discard()
            throw ReaderFailure.cloudBookGenerationClosed
        } catch {
            if case .insufficientStorage? = ReaderFailure.importFailure(from: error) as? ReaderFailure {
                throw ReaderFailure.insufficientStorage
            }
            throw error
        }
    }

    private func assemble(_ file: ReaderFileIdentity, at staging: URL, cache: ReaderCloudDownloadCache?, resume: Bool,
                          recordID: (String) -> CKRecord.ID) async throws -> (verified: Bool, resumed: Bool) {
        try Task.checkCancellation()
        let output: FileHandle
        if let cache {
            output = try cache.openPayload()
        } else {
            try Data().write(to: staging, options: .withoutOverwriting)
            output = try FileHandle(forWritingTo: staging)
        }
        defer { try? output.close() }
        var aggregate = SHA256()
        var digests: [String] = []
        if let cache {
            let recorded = cache.verifiedChunks(maximum: parts(file))
            var offset: UInt64 = 0
            for (index, fingerprint) in (resume ? recorded : []).enumerated() {
                try Task.checkCancellation()
                let length = expectedLength(file, index: index)
                guard let bytes = try output.read(upToCount: length), bytes.count == length,
                      hex(SHA256.hash(data: bytes)) == fingerprint else { break }
                aggregate.update(data: bytes)
                digests.append(fingerprint)
                offset += UInt64(length)
            }
            // Bytes written before an interruption count only after their checkpoint was committed.
            try output.truncate(atOffset: offset)
            try output.seek(toOffset: offset)
            if recorded != digests { try cache.saveVerifiedChunks(digests) }
        }
        let resumed = !digests.isEmpty
        for index in digests.count..<parts(file) {
            try Task.checkCancellation()
            let chunk = try await verifiedChunk(id: recordID(String(index)), length: expectedLength(file, index: index))
            try Task.checkCancellation()
            aggregate.update(data: chunk.bytes)
            try output.write(contentsOf: chunk.bytes)
            if let cache {
                try output.synchronize()
                digests.append(chunk.fingerprint)
                try cache.saveVerifiedChunks(digests)
            }
        }
        guard hex(aggregate.finalize()) == file.fingerprint else { return (false, resumed) }
        try Task.checkCancellation()
        try output.synchronize()
        try output.close()
        return (true, resumed)
    }

    private func verifiedChunk(id: CKRecord.ID, length: Int) async throws -> (bytes: Data, fingerprint: String) {
        guard let record = try await journal.records.fetch(id, ["fingerprint", "length", "asset"]),
              let url = (record["asset"] as? CKAsset)?.fileURL
        else { throw ReaderFailure.cloudFileNotReady }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        let bytes = try stream.read(upToCount: length + 1) ?? Data()
        guard bytes.count == length else { throw ReaderFailure.invalidCloudData }
        let fingerprint = hex(SHA256.hash(data: bytes))
        try checkChunk(record, length: length, fingerprint: fingerprint)
        return (bytes, fingerprint)
    }

    private func hasManifest(_ file: ReaderFileIdentity, id: CKRecord.ID) async throws -> Bool {
        guard let manifest = try await journal.records.fetch(id, ["fingerprint", "length", "parts"]) else { return false }
        try checkManifest(manifest, file)
        return true
    }

    private func validate(_ file: ReaderFileIdentity) throws {
        guard file.isValid else { throw ReaderFailure.invalidCloudData }
    }

    private func parts(_ file: ReaderFileIdentity) -> Int {
        (Int(file.bytes) + Self.chunkSize - 1) / Self.chunkSize
    }

    private func expectedLength(_ file: ReaderFileIdentity, index: Int) -> Int {
        min(Self.chunkSize, Int(file.bytes) - index * Self.chunkSize)
    }

    private func legacyRecordID(_ file: ReaderFileIdentity, suffix: String) -> CKRecord.ID {
        CKRecord.ID(recordName: "\(file.fingerprint).\(suffix)", zoneID: journal.fileZone)
    }

    private func checkManifest(_ record: CKRecord, _ file: ReaderFileIdentity) throws {
        guard record.recordType == "ReaderFileManifestV1", record["fingerprint"] as? String == file.fingerprint,
              (record["length"] as? NSNumber)?.int64Value == file.bytes,
              (record["parts"] as? NSNumber)?.intValue == parts(file) else { throw ReaderFailure.invalidCloudData }
    }

    private func checkChunk(_ record: CKRecord, length: Int, fingerprint: String) throws {
        guard record.recordType == "ReaderFileChunkV1", record["fingerprint"] as? String == fingerprint,
              (record["length"] as? NSNumber)?.intValue == length else { throw ReaderFailure.invalidCloudData }
    }

    private func hex<Digest: Sequence>(_ bytes: Digest) -> String where Digest.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
