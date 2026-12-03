import CloudKit
import CryptoKit
import Foundation

enum ReaderCloudEvent: Sendable {
    case libraryChanged
    case accountChanged
    case report(String)
}

actor ReaderCloudSession: CKSyncEngineDelegate {
    static let catalogZone = CKRecordZone.ID(zoneName: "ReaderLibraryV1", ownerName: CKCurrentUserDefaultName)
    private static let recordType = "ReaderCatalogItemV1"

    private let library: ReaderLibrary
    private let account: String
    private let assets: ReaderCloudAssets
    private let notify: @Sendable (ReaderCloudEvent) async -> Void
    private var engine: CKSyncEngine?
    private var readyToSend: [CKRecord.ID: ReaderPendingChange] = [:]
    private var busy = false
    private var stopped = false
    private var failedInDelegate: (any Error)?
    private var shouldResetCheckpoint = false

    init(library: ReaderLibrary, account: String, assets: ReaderCloudAssets,
         notify: @escaping @Sendable (ReaderCloudEvent) async -> Void) {
        self.library = library
        self.account = account
        self.assets = assets
        self.notify = notify
    }

    func synchronize() async throws -> Bool {
        guard !stopped, !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            let engine = try await connect()
            try await engine.fetchChanges(.init(scope: .zoneIDs([Self.catalogZone])))
            try check(engine)
            var transferError: (any Error)?
            for _ in 0..<12 {
                let changes = try await library.pendingCloudChanges()
                if changes.isEmpty { break }
                try check(engine)
                let prepared = try await prepare(changes, for: engine)
                transferError = prepared.error
                guard !prepared.ids.isEmpty else { break }
                if !prepared.mutations.isEmpty {
                    engine.state.add(pendingRecordZoneChanges: prepared.mutations)
                    try await engine.sendChanges(.init(scope: .recordIDs(prepared.ids)))
                    try check(engine)
                }
                let remaining = try await library.pendingCloudChanges()
                if remaining == changes { break }
            }
            if let transferError { throw transferError }
            return try await library.pendingCloudChanges(limit: 1).isEmpty
        } catch {
            if (error as? CKError)?.code == .changeTokenExpired {
                failedInDelegate = error
                shouldResetCheckpoint = true
            }
            if failedInDelegate != nil {
                if let engine {
                    self.engine = nil
                    readyToSend = [:]
                    await engine.cancelOperations()
                }
                if shouldResetCheckpoint {
                    try await library.resetCloudCheckpoint(account)
                    shouldResetCheckpoint = false
                }
                failedInDelegate = nil
            }
            throw error
        }
    }

    func download(_ book: ReaderBook) async throws -> URL {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        if let existing = try? await library.file(for: book) { return existing }
        let staged = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try await assets.download(ReaderFileIdentity(book), to: staged)
        try await assets.validateAccount()
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        let url = try await library.installCloudFile(staged, for: book)
        await notify(.libraryChanged)
        return url
    }

    func download(_ revision: ReaderPDFRevision) async throws -> URL {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        if let existing = try? await library.file(for: revision) { return existing }
        let staged = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        try await assets.download(revision.file, to: staged)
        try await assets.validateAccount()
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        return try await library.installCloudRevision(staged, for: revision)
    }

    func downloadBackupFile(_ identity: ReaderFileIdentity, to destination: URL) async throws {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        try await assets.validateAccount()
        try await assets.download(identity, to: destination)
        try await assets.validateAccount()
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
    }

    func stop() async {
        stopped = true
        readyToSend = [:]
        if let engine {
            self.engine = nil
            await engine.cancelOperations()
        }
    }

    private func connect() async throws -> CKSyncEngine {
        if let engine { return engine }
        try await assets.validateAccount()
        let database = assets.container.privateCloudDatabase
        let ids = [Self.catalogZone, ReaderCloudAssets.zone]
        let existing = try await database.recordZones(for: ids)
        for id in ids {
            guard let record = existing[id] else { throw ReaderFailure.invalidCloudData }
            do { _ = try record.get() }
            catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                try await assets.validateAccount()
                _ = try await database.save(CKRecordZone(zoneID: id))
            }
        }
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        let checkpoint = try await library.cloudCheckpoint(account)
        let serialization = try checkpoint.map { try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let configuration = CKSyncEngine.Configuration(database: database, stateSerialization: serialization, delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        engine.state.remove(pendingRecordZoneChanges: engine.state.pendingRecordZoneChanges)
        return engine
    }

    private func prepare(_ changes: [ReaderPendingChange], for engine: CKSyncEngine) async throws ->
        (ids: [CKRecord.ID], mutations: [CKSyncEngine.PendingRecordZoneChange], error: (any Error)?) {
        var ids: [CKRecord.ID] = []
        var mutations: [CKSyncEngine.PendingRecordZoneChange] = []
        var transferError: (any Error)?
        for change in changes {
            try check(engine)
            do {
                guard try await library.cloudUpload(for: change) != nil else { continue }
                if change.kind == .book, let bytes = change.payload {
                    let book = try JSONDecoder().decode(ReaderBook.self, from: bytes)
                    if let required = book.pdfRevisionID, try await !library.isPDFRevisionOnCloud(required) { continue }
                    if try await library.cloudSystemFields(for: change)?.isEmpty != false {
                        let source = try await library.file(for: book)
                        try await assets.ensureFile(ReaderFileIdentity(book), source: source)
                    }
                }
                if change.kind == .pdfRevision, let bytes = change.payload {
                    let revision = try JSONDecoder().decode(ReaderPDFRevision.self, from: bytes)
                    if let parent = revision.parentID, try await !library.isPDFRevisionOnCloud(parent) { continue }
                    let source = try await library.file(for: revision)
                    try await assets.ensureFile(revision.file, source: source)
                }
                try check(engine)
                let id = try Self.recordID(change)
                readyToSend[id] = change
                ids.append(id)
                mutations.append(.saveRecord(id))
            } catch {
                try check(engine)
                if error is CancellationError { throw error }
                if case ReaderFailure.cloudAccountChanged = error { throw error }
                transferError = error
            }
        }
        return (ids, mutations, transferError)
    }

    private func check(_ instance: CKSyncEngine) throws {
        try Task.checkCancellation()
        guard !stopped, engine === instance else { throw ReaderFailure.cloudAccountChanged }
        if let failedInDelegate { throw failedInDelegate }
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine)
        async -> CKSyncEngine.FetchChangesOptions {
        var options = context.options
        options.scope = .zoneIDs([Self.catalogZone])
        return options
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine)
        async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard !stopped, engine === syncEngine, failedInDelegate == nil else { return nil }
        let requests = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        var records: [CKRecord] = []
        for request in requests {
            guard case .saveRecord(let id) = request, let change = readyToSend[id], id.zoneID == Self.catalogZone
            else { continue }
            do {
                let upload = try await library.cloudUpload(for: change)
                guard !stopped, engine === syncEngine, failedInDelegate == nil else { return nil }
                guard let upload else {
                    readyToSend.removeValue(forKey: id)
                    syncEngine.state.remove(pendingRecordZoneChanges: [request])
                    continue
                }
                records.append(try Self.encode(change, fields: upload.systemFields))
                if records.count >= 50 { break }
            } catch {
                failedInDelegate = error
                await notify(.report(error.localizedDescription))
                return nil
            }
        }
        return records.isEmpty ? nil : CKSyncEngine.RecordZoneChangeBatch(recordsToSave: records)
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard !stopped, engine === syncEngine, failedInDelegate == nil else { return }
        do {
            switch event {
            case .accountChange(let change):
                if case .signIn(let user) = change.changeType, user == assets.identity { return }
                stopped = true
                await notify(.accountChanged)
            case .fetchedRecordZoneChanges(let changes):
                let updates = try changes.modifications.map(\.record)
                    .filter { $0.recordID.zoneID == Self.catalogZone && $0.recordType == Self.recordType }
                    .map(Self.decode)
                let deletions = Self.makeDeletions(changes.deletions.map(\.recordID))
                try await library.stageCloudChanges(updates + deletions)
            case .stateUpdate(let update):
                let bytes = try JSONEncoder().encode(update.stateSerialization)
                if try await library.advanceCloudCheckpoint(account, to: bytes) {
                    await notify(.libraryChanged)
                }
            case .sentRecordZoneChanges(let changes):
                var uploadedReadingFile = false
                for saved in changes.savedRecords where saved.recordType == Self.recordType {
                    let receipt = try Self.decode(saved)
                    try await library.acknowledgeCloudChange(receipt.change, systemFields: receipt.systemFields)
                    readyToSend.removeValue(forKey: saved.recordID)
                    if receipt.change.kind == .book || receipt.change.kind == .pdfRevision {
                        uploadedReadingFile = true
                    }
                }
                if uploadedReadingFile { await notify(.libraryChanged) }
                for failed in changes.failedRecordSaves {
                    if failed.error.code == .serverRecordChanged, let record = failed.error.serverRecord {
                        try await library.resolveCloudConflict(Self.decode(record))
                        readyToSend.removeValue(forKey: failed.record.recordID)
                        await notify(.libraryChanged)
                    } else {
                        readyToSend.removeValue(forKey: failed.record.recordID)
                        await notify(.report(failed.error.localizedDescription))
                    }
                }
            case .didFetchRecordZoneChanges(let result):
                if let error = result.error {
                    shouldResetCheckpoint = error.code == .changeTokenExpired
                    throw error
                }
            default: break
            }
        } catch {
            failedInDelegate = error
            await notify(.report(error.localizedDescription))
        }
    }

    private static func recordID(_ change: ReaderPendingChange) throws -> CKRecord.ID {
        CKRecord.ID(recordName: "\(change.kind.rawValue).\(try change.catalogRecordKey())", zoneID: catalogZone)
    }

    private static func decodeID(_ id: CKRecord.ID) -> (ReaderRecordKind, String)? {
        let parts = id.recordName.split(separator: ".", maxSplits: 1)
        guard id.zoneID == catalogZone, parts.count == 2,
              let kind = ReaderRecordKind(rawValue: String(parts[0])) else { return nil }
        return (kind, String(parts[1]))
    }

    private static func encode(_ change: ReaderPendingChange, fields: Data?) throws -> CKRecord {
        try ReaderCloudMerge.decode(change)
        let id = try recordID(change)
        let record: CKRecord
        if let fields, !fields.isEmpty {
            let decoder = try NSKeyedUnarchiver(forReadingFrom: fields)
            decoder.requiresSecureCoding = true
            defer { decoder.finishDecoding() }
            guard let decoded = CKRecord(coder: decoder), decoded.recordID == id, decoded.recordType == recordType
            else { throw ReaderFailure.invalidCloudData }
            record = decoded
        } else {
            record = CKRecord(recordType: recordType, recordID: id)
        }
        record["operationVersion"] = change.version
        record["tombstone"] = (change.payload == nil) as NSNumber
        record["body"] = change.payload as NSData?
        return record
    }

    private static func decode(_ record: CKRecord) throws -> ReaderRemoteRecord {
        guard record.recordType == recordType, let (kind, key) = decodeID(record.recordID),
              let version = record["operationVersion"] as? String,
              let removed = (record["tombstone"] as? NSNumber)?.boolValue else { throw ReaderFailure.invalidCloudData }
        let payload = removed ? nil : record["body"] as? Data
        guard removed || payload != nil else { throw ReaderFailure.invalidCloudData }
        let id = kind == .book ? String(key.prefix { $0 != ":" }) : key
        let change = ReaderPendingChange(kind: kind, id: id, version: version, payload: payload)
        try ReaderCloudMerge.decode(change)
        guard try change.catalogRecordKey() == key else { throw ReaderFailure.invalidCloudData }
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return ReaderRemoteRecord(change: change, systemFields: coder.encodedData)
    }

    private static func makeDeletions(_ ids: [CKRecord.ID]) -> [ReaderRemoteRecord] {
        ids.compactMap { id in
            guard let (kind, key) = decodeID(id), kind != .bookClosure,
                  kind != .book || !key.contains(":") else { return nil }
            let fingerprint = SHA256.hash(data: Data(id.recordName.utf8))
                .map { String(format: "%02x", $0) }.joined()
            return ReaderRemoteRecord(change: ReaderPendingChange(
                kind: kind, id: key, version: "removed-\(fingerprint)", payload: nil), systemFields: Data())
        }
    }
}
