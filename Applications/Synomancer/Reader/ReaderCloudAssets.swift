import CloudKit
import CryptoKit
import Foundation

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

struct ReaderCloudAssetTransfer: Sendable {
    enum DownloadSource: Sendable { case scoped, legacy }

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
        let stage = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try await readFile(file, for: scope, source: .legacy, to: stage)
        try await ensureFile(file, for: scope, source: stage)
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
        if try await hasNoteAttachmentManifest(attachment) { return }
        let file = attachment.file
        let recordID: (String) -> CKRecord.ID = { noteRecordID(attachment, suffix: $0) }
        guard let source else { throw ReaderFailure.cloudFileNotReady }
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        try await writeFile(file, from: handle, recordID: recordID, save: saveNoteFileRecord,
                            betweenChunks: betweenChunks)
    }

    private func saveNoteFileRecord(_ record: CKRecord) async throws -> CKRecord {
        do {
            guard let saved = try await journal.records.save([record], [])[record.recordID]
            else { throw ReaderFailure.invalidCloudData }
            return saved
        } catch let conflict as ReaderCloudWriteConflict where conflict.id == record.recordID {
            if let saved = try await journal.records.fetch(record.recordID, ["fingerprint", "length", "parts"]) {
                return saved
            }
            throw conflict
        }
    }

    private func noteRecordID(_ attachment: ReaderNoteAttachment, suffix: String) -> CKRecord.ID {
        .init(recordName: "note-attachment.\(attachment.id.uuidString).\(attachment.file.fingerprint).\(suffix)",
              zoneID: journal.fileZone)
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

    func download(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration, to destination: URL) async throws
        -> DownloadSource {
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
        try await readFile(file, for: scope, source: source, to: destination)
        return source
    }

    private func readFile(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration,
                          source: DownloadSource, to destination: URL) async throws {
        try await readFile(file, to: destination,
                           recordID: { suffix in source == .legacy ? legacyRecordID(file, suffix: suffix)
                               : journal.fileRecordID(file, scope: scope, suffix: suffix) },
                           confirm: { try await journal.ensureReadable(scope) })
    }

    func downloadNoteAttachment(_ attachment: ReaderNoteAttachment, to destination: URL) async throws {
        guard try await hasNoteAttachmentManifest(attachment) else { throw ReaderFailure.cloudFileNotReady }
        try await readFile(attachment.file, to: destination, recordID: { noteRecordID(attachment, suffix: $0) })
    }

    func hasNoteAttachmentManifest(_ attachment: ReaderNoteAttachment) async throws -> Bool {
        guard attachment.isValid else { throw ReaderFailure.invalidCloudData }
        return try await hasManifest(attachment.file, id: noteRecordID(attachment, suffix: "manifest"))
    }

    private func readFile(_ file: ReaderFileIdentity, to destination: URL, recordID: (String) -> CKRecord.ID,
                          confirm: () async throws -> Void = {}) async throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: destination) } }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var aggregate = SHA256()
        for index in 0..<parts(file) {
            try Task.checkCancellation()
            let id = recordID(String(index))
            let chunk = try await verifiedChunk(id: id, length: expectedLength(file, index: index))
            aggregate.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        guard hex(aggregate.finalize()) == file.fingerprint else { throw ReaderFailure.invalidCloudData }
        try await confirm()
        try output.synchronize()
        complete = true
    }

    private func verifiedChunk(id: CKRecord.ID, length: Int) async throws -> Data {
        guard let record = try await journal.records.fetch(id, ["fingerprint", "length", "asset"]),
              let url = (record["asset"] as? CKAsset)?.fileURL
        else { throw ReaderFailure.cloudFileNotReady }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        let bytes = try stream.read(upToCount: length + 1) ?? Data()
        guard bytes.count == length else { throw ReaderFailure.invalidCloudData }
        try checkChunk(record, length: length, fingerprint: hex(SHA256.hash(data: bytes)))
        return bytes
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
