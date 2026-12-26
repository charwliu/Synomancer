import CloudKit
import CryptoKit
import Foundation

enum ReaderCloudEvent: Sendable {
    case libraryChanged
    case progressChanged
    case legacyAssetQueued
    case catalogRetryNeeded(any Error)
    case accountChanged
    case report(String)
    case recordIssue(ReaderCloudRecordIssue)
}

actor ReaderCloudSession: CKSyncEngineDelegate {
    struct SyncResult: Sendable {
        let complete: Bool
        let cleanupPending: Bool
        let continueOriginalUploads: Bool
        let nextLegacyAssetAttempt: Date?
    }

    static let catalogZone = CKRecordZone.ID(zoneName: "ReaderLibraryV1", ownerName: CKCurrentUserDefaultName)
    private static let recordType = "ReaderCatalogItemV1"
    private static let noteGitCommitRecordType = "ReaderNoteGitCommitV1"
    private static let noteRevisionRecordType = "ReaderNoteRevisionV1"
    private static let noteOrganizationRecordType = "ReaderNoteOrganizationV1"
    private static let noteTagAndPinRecordType = "ReaderNoteOrganizationV2"
    private static let noteAttachmentRecordType = "ReaderNoteAttachmentV1"
    private static let noteLifecycleRecordType = "ReaderNoteLifecycleV1"
    private static let noteRevisionRetirementRecordType = "ReaderNoteRevisionRetirementV1"
    private static let editionRecordType = "ReaderDerivedEPUBV1"
    private static let generationRecordType = "ReaderCatalogGenerationV1"
    private static let aiHistoryRecordType = "ReaderAIHistoryV1"

    private let library: ReaderLibrary
    nonisolated let account: String
    // Replay once on upgrade to fetch organization records a legacy client skipped.
    private var catalogCheckpoint: String { "\(account):catalog-v6" }
    private let assets: ReaderCloudAssets
    private let notify: @Sendable (ReaderCloudEvent) async -> Void
    private var engine: CKSyncEngine?
    private var engineConnection: Task<CKSyncEngine, Error>?
    private var catalogPull: (id: UUID, task: Task<Void, Error>)?
    private var readyToSend: [CKRecord.ID: ReaderPendingChange] = [:]
    // The engine can deliver individual save failures to its delegate during a send.
    private var activeSend: (ids: Set<CKRecord.ID>, failure: CKError?)?
    private var busy = false
    private var stopped = false
    private var failedInDelegate: (any Error)?
    private var shouldResetCheckpoint = false
    private var attachmentCacheCursor: UUID?
    private var cloudAttachmentCursor: UUID?

    init(library: ReaderLibrary, account: String, assets: ReaderCloudAssets,
         notify: @escaping @Sendable (ReaderCloudEvent) async -> Void) {
        self.library = library
        self.account = account
        self.assets = assets
        self.notify = notify
    }

    func synchronize() async throws -> SyncResult {
        guard !stopped, !busy else {
            return .init(complete: false, cleanupPending: false, continueOriginalUploads: false, nextLegacyAssetAttempt: nil)
        }
        busy = true
        defer { busy = false }
        // A background delegate callback may have failed between explicit sync passes.
        if failedInDelegate != nil { try await discardFailedEngine() }
        do {
            let engine = try await connect()
            try await fetchCatalogChanges(using: engine)
            try check(engine)
            _ = try await sendChanges(.catalog, using: engine)
            let journal = assets.journal
            for scope in try await library.pendingCloudAssetCleanup() {
                try check(engine)
                if try await journal.reap(scope) {
                    try check(engine)
                    try await library.finishCloudAssetCleanup(scope)
                    await notify(.libraryChanged)
                }
            }
            let originalError = try await uploadOriginals(using: engine)
            let revisionError = try await sendChanges(.revisions, using: engine)
            let catalogError = try await sendChanges(.catalog, using: engine)
            if let error = originalError ?? revisionError ?? catalogError { throw error }
            try await migrateLegacyAssets(using: engine)
            let moreCloudAttachments = try await reclaimCloudNoteAttachments(using: engine)
            let moreAttachmentCaches = try await reclaimNoteAttachmentCaches(using: engine)
            try check(engine)
            if !moreCloudAttachments, !moreAttachmentCaches, try await library.finishCloudSyncIfDrained() {
                try check(engine)
                return .init(complete: true, cleanupPending: false, continueOriginalUploads: false, nextLegacyAssetAttempt: nil)
            }
            let hasOriginals = try await !library.pendingCloudOriginalUploads(limit: 1).isEmpty
            let hasCleanup = try await !library.pendingCloudAssetCleanup(limit: 1).isEmpty
            let nextLegacyAssetAttempt = try await library.nextLegacyCloudAssetAttempt()
            try check(engine)
            return .init(complete: false, cleanupPending: hasCleanup || moreCloudAttachments || moreAttachmentCaches,
                         continueOriginalUploads: hasOriginals,
                         nextLegacyAssetAttempt: nextLegacyAssetAttempt)
        } catch {
            if (error as? CKError)?.code == .changeTokenExpired {
                failedInDelegate = error
                shouldResetCheckpoint = true
            }
            let failure = failedInDelegate ?? error
            if failedInDelegate != nil { try await discardFailedEngine() }
            throw failure
        }
    }

    private func reclaimCloudNoteAttachments(using engine: CKSyncEngine) async throws -> Bool {
        let batchSize = 4
        let candidates = try await library.reclaimableCloudNoteAttachments(after: cloudAttachmentCursor, limit: batchSize + 1)
        let batch = candidates.prefix(batchSize)
        for attachment in batch {
            try check(engine)
            let stillUnreferenced: @Sendable () async throws -> Bool = {
                try await self.check(engine)
                return try await self.library.canReclaimCloudNoteAttachment(attachment)
            }
            let betweenChunks: @Sendable () async throws -> Void = { try await self.check(engine) }
            do {
                do {
                    try await assets.transfer.reclaimNoteAttachment(attachment, stillUnreferenced: stillUnreferenced,
                                                                    betweenChunks: betweenChunks)
                } catch ReaderFailure.cloudFileNotReady {
                    try await assets.transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: {
                        try await self.check(engine)
                        do { return try await self.library.file(for: attachment) }
                        catch ReaderNoteAttachmentError.notDownloaded { return nil }
                    }, betweenChunks: betweenChunks)
                    try await assets.transfer.reclaimNoteAttachment(attachment, stillUnreferenced: stillUnreferenced,
                                                                    betweenChunks: betweenChunks)
                }
            } catch ReaderFailure.cloudFileNotReady {
                continue
            } catch ReaderFailure.invalidCloudData {
                await notify(.report(ReaderFailure.invalidCloudData.localizedDescription))
            } catch ReaderNoteAttachmentError.integrity {
                await notify(.report(ReaderNoteAttachmentError.integrity.localizedDescription))
            }
        }
        let more = candidates.count > batchSize
        cloudAttachmentCursor = more ? batch.last?.id : nil
        return more
    }

    private func reclaimNoteAttachmentCaches(using engine: CKSyncEngine) async throws -> Bool {
        let batchSize = 8
        let candidates = try await library.reclaimableNoteAttachmentCaches(after: attachmentCacheCursor, limit: batchSize + 1)
        let batch = candidates.prefix(batchSize)
        var verified: [ReaderNoteAttachment] = []
        for attachment in batch {
            try check(engine)
            do {
                try await assets.transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: {
                    try await self.check(engine)
                    do { return try await self.library.file(for: attachment) }
                    catch ReaderNoteAttachmentError.notDownloaded { return nil }
                }, betweenChunks: {
                    try await self.check(engine)
                })
                verified.append(attachment)
            } catch ReaderFailure.cloudFileNotReady {
                continue
            } catch ReaderFailure.invalidCloudData {
                await notify(.report(ReaderFailure.invalidCloudData.localizedDescription))
            } catch ReaderNoteAttachmentError.integrity {
                await notify(.report(ReaderNoteAttachmentError.integrity.localizedDescription))
            }
        }
        try check(engine)
        if try await library.reclaimNoteAttachmentCaches(verified) { await notify(.libraryChanged) }
        let more = candidates.count > batchSize
        attachmentCacheCursor = more ? batch.last?.id : nil
        return more
    }

    private func discardFailedEngine() async throws {
        if let engine {
            self.engine = nil
            cancelCatalogPull()
            readyToSend.removeAll()
            await engine.cancelOperations()
        }
        if shouldResetCheckpoint {
            try await library.resetCloudCheckpoint(account, discardInbox: false)
            shouldResetCheckpoint = false
        }
        failedInDelegate = nil
    }

    private func sendChanges(_ batch: ReaderCloudChangeBatch, using engine: CKSyncEngine) async throws -> (any Error)? {
        var transferError: (any Error)?
        for _ in 0..<12 {
            let changes = try await library.pendingCloudChanges(batch: batch)
            if changes.isEmpty { return nil }
            try check(engine)
            let prepared = try await prepare(changes, for: engine)
            transferError = prepared.error
            if !prepared.mutations.isEmpty {
                activeSend = (Set(prepared.ids), nil)
                defer { activeSend = nil }
                engine.state.add(pendingRecordZoneChanges: prepared.mutations)
                do {
                    try await engine.sendChanges(.init(scope: .recordIDs(prepared.ids)))
                } catch {
                    try check(engine)
                    if let failure = activeSend?.failure,
                       let wait = ReaderCloudRetry.delay(for: failure, minimum: 0),
                       wait >= (ReaderCloudRetry.delay(for: error, minimum: 0) ?? 0) {
                        throw failure
                    }
                    throw error
                }
                try check(engine)
                if let failure = activeSend?.failure { throw failure }
            }
            if try await library.pendingCloudChanges(batch: batch) == changes { break }
        }
        return transferError
    }

    private func uploadOriginals(using engine: CKSyncEngine) async throws -> (any Error)? {
        var transferError: (any Error)?
        for book in try await library.pendingCloudOriginalUploads() {
            try check(engine)
            do {
                let source = try await library.managedFileForCloudUpload(book)
                try await upload(ReaderFileIdentity(book), for: book.generation, from: source, using: engine)
                try check(engine)
                try await library.confirmCloudOriginal(book.generation)
            } catch ReaderFailure.cloudBookGenerationClosed {
                try check(engine)
                try await fetchCatalogChanges(using: engine, afterInFlightPull: true)
            } catch {
                try check(engine)
                if error is CancellationError { throw error }
                if case ReaderFailure.cloudAccountChanged = error { throw error }
                if ReaderCloudRetry.delay(for: error, minimum: 0) != nil { throw error }
                transferError = error
            }
        }
        return transferError
    }

    private func upload(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration, from source: URL,
                        using engine: CKSyncEngine) async throws {
        try await assets.transfer.ensureFile(file, for: scope, source: source) {
            try await self.check(engine)
            _ = try await self.sendChanges(.catalog, using: engine)
        }
    }

    func refreshCitationCatalog() async throws {
        try Task.checkCancellation()
        let engine = try await connect()
        try await fetchCatalogChanges(using: engine, afterInFlightPull: true)
        try check(engine)
    }

    private func fetchCatalogChanges(using engine: CKSyncEngine, afterInFlightPull: Bool = false) async throws {
        try check(engine)
        if afterInFlightPull, let current = catalogPull {
            // The in-flight request may have started before the new request or notification.
            try await current.task.value
            try check(engine)
        }
        if let current = catalogPull {
            try await current.task.value
            return
        }
        let id = UUID()
        let task = Task {
            defer {
                if catalogPull?.id == id { catalogPull = nil }
            }
            try await pullCatalogRestoringExpiredCursor(using: engine)
        }
        catalogPull = (id, task)
        try await task.value
    }

    private func cancelCatalogPull() {
        catalogPull?.task.cancel()
        catalogPull = nil
    }

    private func pullCatalogRestoringExpiredCursor(using engine: CKSyncEngine) async throws {
        do {
            try await pullCatalog(using: engine)
        } catch ReaderNoteError.operationConflict {
            try check(engine)
            try await pullCatalog(using: engine)
        } catch let error as CKError where error.code == .changeTokenExpired {
            try check(engine)
            try await library.resetCloudCheckpoint(catalogCheckpoint)
            try await pullCatalog(using: engine)
        }
    }

    private func pullCatalog(using engine: CKSyncEngine) async throws {
        let database = assets.container.privateCloudDatabase
        var token = try await library.cloudCatalogCursor(catalogCheckpoint)
        let fields = ["operationVersion", "tombstone", "body"]
        var more: Bool
        repeat {
            try check(engine)
            try await assets.validateAccount()
            let changes = try await database.recordZoneChanges(inZoneWith: Self.catalogZone, since: token, desiredKeys: fields)
            try await assets.validateAccount()
            try check(engine)
            var updates: [ReaderRemoteRecord] = []
            for (id, result) in changes.modificationResultsByID {
                var version: String?
                do {
                    let record = try result.get().record
                    version = record["operationVersion"] as? String
                    if Self.isCatalogRecord(record) { updates.append(try Self.decode(record)) }
                } catch {
                    await reportRecordIssue(.incoming, name: id.recordName, version: version, error: error, using: engine)
                    throw error
                }
            }
            let deletions = Self.makeDeletions(changes.deletions.map(\.recordID))
            token = changes.changeToken
            let checkpoint = try NSKeyedArchiver.archivedData(withRootObject: changes.changeToken, requiringSecureCoding: true)
            if try await library.applyCloudCatalogPage(updates + deletions, account: catalogCheckpoint, checkpoint: checkpoint) {
                await notify(.libraryChanged)
            }
            more = changes.moreComing
        } while more
    }

    func download(_ book: ReaderBook) async throws -> URL {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        if let existing = try? await library.file(for: book) { return existing }
        let file = ReaderFileIdentity(book)
        let checkpoint = try await library.bookDownloadCheckpoint(for: book.generation)
        defer { withExtendedLifetime(checkpoint.lease) {} }
        let (url, source) = try await assets.transfer.withDownloadedFile(
            file, for: book.generation, cacheDirectory: checkpoint.directory
        ) { [self] staged, source in
            try await checkDownloadAccount()
            return (try await library.installCloudFile(staged, for: book), source)
        }
        if source == .legacy { await queueLegacyAsset(file, for: book.generation) }
        await notify(.libraryChanged)
        return url
    }

    func download(_ edition: ReaderDerivedEPUB) async throws -> URL {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        if let existing = try? await library.file(for: edition) { return existing }
        guard edition.folderBacked != true else { throw ReaderBookFolder.Failure.fileUnavailable }
        let checkpoint = try await library.bookDownloadCheckpoint(for: edition.generation)
        defer { withExtendedLifetime(checkpoint.lease) {} }
        return try await assets.transfer.withDownloadedFile(
            edition.file, for: edition.generation, cacheDirectory: checkpoint.directory
        ) { [self] staged, _ in
            try await checkDownloadAccount()
            return try await library.installCloudEdition(staged, for: edition)
        }
    }

    func download(_ revision: ReaderPDFRevision) async throws -> URL {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        if let existing = try? await library.file(for: revision) { return existing }
        guard revision.folderBacked != true else { throw ReaderBookFolder.Failure.fileUnavailable }
        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
        let checkpoint = try await library.bookDownloadCheckpoint(for: scope)
        defer { withExtendedLifetime(checkpoint.lease) {} }
        let (url, source) = try await assets.transfer.withDownloadedFile(
            revision.file, for: scope, cacheDirectory: checkpoint.directory
        ) { [self] staged, source in
            try await checkDownloadAccount()
            return (try await library.installCloudRevision(staged, for: revision), source)
        }
        if source == .legacy { await queueLegacyAsset(revision.file, for: scope) }
        return url
    }

    func downloadBackupFile(_ identity: ReaderFileIdentity, scopes: [ReaderBookGeneration], to destination: URL)
        async throws {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        var seen = Set<ReaderBookGeneration>()
        for scope in scopes where seen.insert(scope).inserted {
            do {
                let checkpoint = try await library.bookDownloadCheckpoint(for: scope)
                defer { withExtendedLifetime(checkpoint.lease) {} }
                let source = try await assets.transfer.withDownloadedFile(
                    identity, for: scope, cacheDirectory: checkpoint.directory
                ) { [self] staged, source in
                    try await checkDownloadAccount()
                    try ReaderCloudAssetTransfer.publishCopy(from: staged, to: destination)
                    return source
                }
                if source == .legacy { await queueLegacyAsset(identity, for: scope) }
                return
            } catch ReaderFailure.cloudFileNotReady {
                try? FileManager.default.removeItem(at: destination)
            } catch ReaderFailure.cloudBookGenerationClosed {
                try? FileManager.default.removeItem(at: destination)
            }
        }
        throw ReaderFailure.cloudFileNotReady
    }

    private func checkDownloadAccount() async throws {
        try await assets.validateAccount()
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
    }

    func download(_ attachment: ReaderNoteAttachment) async throws -> URL {
        try await withDownloadedNoteAttachment(attachment) { [library] staged in
            try await library.installNoteAttachment(staged, for: attachment)
        }
    }

    func downloadNoteAttachment(_ attachment: ReaderNoteAttachment, to destination: URL) async throws {
        try await withDownloadedNoteAttachment(attachment) { staged in
            try ReaderCloudAssetTransfer.publishCopy(from: staged, to: destination)
        }
    }

    private func withDownloadedNoteAttachment<Result: Sendable>(_ attachment: ReaderNoteAttachment,
                                                                 use: @Sendable (URL) async throws -> Result) async throws -> Result {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        let cache = try await library.noteAttachmentDownloadCache(for: attachment)
        return try await assets.transfer.withDownloadedNoteAttachment(attachment, cache: cache) { [self] staged in
            try await checkDownloadAccount()
            return try await use(staged)
        }
    }

    private func queueLegacyAsset(_ file: ReaderFileIdentity, for scope: ReaderBookGeneration) async {
        guard !stopped, scope.number == 0 else { return }
        do {
            if try await library.queueLegacyCloudAsset(.init(bookID: scope.bookID, file: file)) {
                await notify(.legacyAssetQueued)
            }
        } catch {
            if !stopped { await notify(.report(error.localizedDescription)) }
        }
    }

    private func migrateLegacyAssets(using engine: CKSyncEngine) async throws {
        for asset in try await library.pendingLegacyCloudAssets(limit: 2) {
            try check(engine)
            do {
                if try await library.canMigrateLegacyCloudAsset(asset) {
                    do { try await assets.transfer.migrateLegacyFile(asset.file, for: asset.scope) }
                    catch ReaderFailure.cloudBookGenerationClosed {}
                }
                try check(engine)
                try await library.finishLegacyCloudAsset(asset)
            } catch {
                try check(engine)
                if error is CancellationError { throw error }
                if case ReaderFailure.cloudAccountChanged = error { throw error }
                let retry = ReaderCloudRetry.delay(for: error, minimum: 60)
                try await library.deferLegacyCloudAsset(asset, until: Date(timeIntervalSinceNow: retry ?? 60))
                await notify(.report(error.localizedDescription))
                if retry != nil { throw error }
            }
        }
    }

    func stop() async {
        stopped = true
        engineConnection?.cancel()
        cancelCatalogPull()
        readyToSend = [:]
        if let engine {
            self.engine = nil
            await engine.cancelOperations()
        }
    }

    private func connect() async throws -> CKSyncEngine {
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        if let engine { return engine }
        if let engineConnection { return try await engineConnection.value }
        let connection = Task { try await openEngine() }
        engineConnection = connection
        defer { engineConnection = nil }
        return try await connection.value
    }

    private func openEngine() async throws -> CKSyncEngine {
        try await assets.validateAccount()
        let database = assets.container.privateCloudDatabase
        let ids = [Self.catalogZone, ReaderCloudAssets.zone]
        let existing = try await database.recordZones(for: ids)
        for id in ids {
            guard let record = existing[id] else { throw ReaderFailure.invalidCloudData }
            let zone: CKRecordZone
            do { zone = try record.get() }
            catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
                try await assets.validateAccount()
                zone = try await database.save(CKRecordZone(zoneID: id))
            }
            guard zone.capabilities.contains(.atomic) else { throw ReaderFailure.invalidCloudData }
        }
        let serialization = try await library.cloudEngineState(account)
        guard !stopped else { throw ReaderFailure.cloudAccountChanged }
        try Task.checkCancellation()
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
                guard let original = try await library.cloudUpload(for: change) else { continue }
                if change.kind == .book, let bytes = change.payload {
                    let book = try JSONDecoder().decode(ReaderBook.self, from: bytes)
                    if original.systemFields?.isEmpty != false, book.originalFileUploaded != false {
                        try await library.stageOriginalUploadBeforePublishing(change, for: book)
                        continue
                    }
                    if let required = book.epubRevisionID, try await !library.isEPUBRevisionOnCloud(required) { continue }
                    if book.originalFileUploaded != false, let required = book.pdfRevisionID,
                       try await !library.isPDFRevisionOnCloud(required) { continue }
                }
                if change.kind == .epubRevision, let bytes = change.payload {
                    let edition = try JSONDecoder().decode(ReaderDerivedEPUB.self, from: bytes)
                    if edition.folderBacked != true, original.publishedRevisionFile != edition.file {
                        let source = try await library.file(for: edition)
                        try await upload(edition.file, for: edition.generation, from: source, using: engine)
                    }
                }
                if change.kind == .pdfRevision, let bytes = change.payload {
                    let revision = try JSONDecoder().decode(ReaderPDFRevision.self, from: bytes)
                    if let parent = revision.parentID, try await !library.isPDFRevisionOnCloud(parent) { continue }
                    if revision.folderBacked != true, original.publishedRevisionFile != revision.file {
                        let source: URL?
                        if revision.retired == true {
                            // Publishing a retirement never requires re-downloading discarded bytes.
                            if original.systemFields?.isEmpty == false {
                                source = nil
                            } else {
                                source = try? await library.file(for: revision)
                            }
                        } else {
                            source = try await library.file(for: revision)
                        }
                        if let source {
                            let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
                            try await upload(revision.file, for: scope, from: source, using: engine)
                        }
                    }
                }
                if change.kind == .noteAttachment, let bytes = change.payload {
                    let attachment = try JSONDecoder().decode(ReaderNoteAttachment.self, from: bytes)
                    let source = try? await library.file(for: attachment, verify: false)
                    try await assets.transfer.ensureNoteAttachment(attachment, source: source) {
                        try await self.check(engine)
                    }
                }
                try check(engine)
                if let payload = change.payload {
                    let closing = change.kind == .bookClosure
                    let scope = closing ? try JSONDecoder().decode(ReaderBookClosure.self, from: payload).scope
                        : try change.scope()
                    if let scope {
                        try await publish(change, scope: scope, closing: closing, engine: engine)
                        continue
                    }
                }
                let id = try Self.recordID(change)
                readyToSend[id] = change
                ids.append(id)
                mutations.append(.saveRecord(id))
            } catch {
                try check(engine)
                if error is CancellationError { throw error }
                if case ReaderFailure.cloudAccountChanged = error { throw error }
                await reportRecordIssue(.upload, name: "\(change.kind.rawValue).\(change.id)",
                                        version: change.version, error: error, using: engine)
                if ReaderCloudRetry.delay(for: error, minimum: 0) != nil { throw error }
                transferError = error
            }
        }
        return (ids, mutations, transferError)
    }

    private func publish(_ change: ReaderPendingChange, scope: ReaderBookGeneration, closing: Bool, engine: CKSyncEngine)
        async throws {
        guard let upload = try await library.prepareCloudUpload(for: change) else { return }
        try check(engine)
        let record = try Self.encode(change, fields: upload.systemFields)
        let journal = assets.journal
        do {
            let receipt = try Self.decode(try await journal.publish(record, for: scope, closing: closing))
            try check(engine)
            try await library.acknowledgeCloudChange(receipt.change, systemFields: receipt.systemFields)
            if closing || change.kind == .book || change.kind.isFileRevision { await notify(.libraryChanged) }
        } catch let conflict as ReaderCloudWriteConflict where conflict.id == record.recordID {
            let server = if let snapshot = conflict.server { snapshot } else {
                try await journal.records.fetch(conflict.id, nil)
            }
            guard let server else { throw conflict }
            try check(engine)
            try await library.resolveCloudConflict(Self.decode(server))
            await notify(.libraryChanged)
        }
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
        var payloadBytes = 0
        for request in requests {
            guard case .saveRecord(let id) = request, let change = readyToSend[id], id.zoneID == Self.catalogZone
            else { continue }
            let bytes = change.payload?.count ?? 0
            // Keep catalog requests bounded when several large revisions are queued offline.
            if !records.isEmpty, payloadBytes + bytes > 1536 * 1024 { break }
            do {
                let upload = try await library.prepareCloudUpload(for: change)
                guard !stopped, engine === syncEngine, failedInDelegate == nil else { return nil }
                guard let upload else {
                    readyToSend.removeValue(forKey: id)
                    syncEngine.state.remove(pendingRecordZoneChanges: [request])
                    continue
                }
                records.append(try Self.encode(change, fields: upload.systemFields))
                payloadBytes += bytes
                if records.count >= 50 { break }
            } catch {
                await reportRecordIssue(.upload, name: id.recordName, version: change.version,
                                        error: error, using: syncEngine)
                await recordDelegateFailure(error, using: syncEngine)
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
                cancelCatalogPull()
                await notify(.accountChanged)
            case .fetchedRecordZoneChanges(let changes):
                if changes.modifications.contains(where: { Self.decodeID($0.record.recordID) != nil })
                    || changes.deletions.contains(where: { Self.decodeID($0.recordID) != nil }) {
                    // Commit within the engine's background wake, before returning to the system.
                    do {
                        try await fetchCatalogChanges(using: syncEngine, afterInFlightPull: true)
                    } catch {
                        guard !stopped, engine === syncEngine, !Task.isCancelled else { return }
                        await notify(.report(error.localizedDescription))
                        await notify(.catalogRetryNeeded(error))
                    }
                }
            case .stateUpdate(let update):
                let bytes = try JSONEncoder().encode(update.stateSerialization)
                try await library.saveCloudEngineCheckpoint(account, to: bytes)
            case .sentRecordZoneChanges(let changes):
                var uploadedReadingFile = false
                for saved in changes.savedRecords where Self.isCatalogRecord(saved) {
                    let receipt = try Self.decode(saved)
                    try await library.acknowledgeCloudChange(receipt.change, systemFields: receipt.systemFields)
                    readyToSend.removeValue(forKey: saved.recordID)
                    if receipt.change.kind == .book || receipt.change.kind.isFileRevision {
                        uploadedReadingFile = true
                    }
                }
                if uploadedReadingFile { await notify(.libraryChanged) }
                else if !changes.savedRecords.isEmpty { await notify(.progressChanged) }
                for failed in changes.failedRecordSaves {
                    if failed.error.code == .serverRecordChanged, let record = failed.error.serverRecord {
                        try await library.resolveCloudConflict(Self.decode(record))
                        readyToSend.removeValue(forKey: failed.record.recordID)
                        await notify(.libraryChanged)
                    } else {
                        readyToSend.removeValue(forKey: failed.record.recordID)
                        if activeSend?.ids.contains(failed.record.recordID) == true,
                           let wait = ReaderCloudRetry.delay(for: failed.error, minimum: 0) {
                            let previous = activeSend?.failure.flatMap { ReaderCloudRetry.delay(for: $0, minimum: 0) }
                            if wait > (previous ?? -1) { activeSend?.failure = failed.error }
                        }
                        await reportRecordIssue(.upload, name: failed.record.recordID.recordName,
                                                version: failed.record["operationVersion"] as? String,
                                                error: failed.error, using: syncEngine)
                        await notify(.report(failed.error.localizedDescription))
                    }
                }
            case .didFetchRecordZoneChanges(let result):
                if let error = result.error { throw error }
            default: break
            }
        } catch {
            await recordDelegateFailure(error, using: syncEngine)
        }
    }

    private func reportRecordIssue(_ stage: ReaderCloudRecordStage, name: String, version: String?,
                                   error: any Error, using instance: CKSyncEngine) async {
        guard !stopped, engine === instance, !Task.isCancelled, !(error is CancellationError) else { return }
        await notify(.recordIssue(.init(stage: stage, recordName: name, version: version, message: error.localizedDescription)))
    }

    private func recordDelegateFailure(_ error: any Error, using instance: CKSyncEngine) async {
        guard !stopped, engine === instance, failedInDelegate == nil, !Task.isCancelled else { return }
        failedInDelegate = error
        shouldResetCheckpoint = (error as? CKError)?.code == .changeTokenExpired
        let retryWhileIdle = !busy && ReaderCloudRetry.delay(for: error, minimum: 0) != nil
        await notify(.report(error.localizedDescription))
        if retryWhileIdle, !stopped, engine === instance {
            await notify(.catalogRetryNeeded(error))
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

    private static func isCatalogRecord(_ record: CKRecord) -> Bool {
        record.recordType == recordType || record.recordType == generationRecordType
            || record.recordType == editionRecordType || record.recordType == noteRevisionRecordType || record.recordType == noteGitCommitRecordType
            || record.recordType == aiHistoryRecordType || record.recordType == noteOrganizationRecordType
            || record.recordType == noteTagAndPinRecordType || record.recordType == noteAttachmentRecordType
            || record.recordType == noteLifecycleRecordType || record.recordType == noteRevisionRetirementRecordType
    }

    private static func type(for change: ReaderPendingChange) throws -> String {
        if change.kind.isAIHistory { return aiHistoryRecordType }
        if change.kind == .noteAttachment { return noteAttachmentRecordType }
        if change.kind == .noteLifecycle { return noteLifecycleRecordType }
        if change.kind == .noteRevisionRetirement { return noteRevisionRetirementRecordType }
        if change.kind.isNoteTagOrPin { return noteTagAndPinRecordType }
        if change.kind.isNoteOrganization { return noteOrganizationRecordType }
        if change.kind == .noteGitCommit { return noteGitCommitRecordType }
        if change.kind == .noteRevision { return noteRevisionRecordType }
        if change.kind == .epubRevision { return editionRecordType }
        if change.kind == .bookClosure { return generationRecordType }
        return try (change.scope()?.number ?? 0) > 0 ? generationRecordType : recordType
    }

    private static func encode(_ change: ReaderPendingChange, fields: Data?) throws -> CKRecord {
        try ReaderCloudMerge.decode(change)
        let id = try recordID(change)
        let type = try type(for: change)
        let record: CKRecord
        if let fields, !fields.isEmpty {
            let decoder = try NSKeyedUnarchiver(forReadingFrom: fields)
            decoder.requiresSecureCoding = true
            defer { decoder.finishDecoding() }
            guard let decoded = CKRecord(coder: decoder), decoded.recordID == id, isCatalogRecord(decoded),
                  change.payload == nil || decoded.recordType == type
            else { throw ReaderFailure.invalidCloudData }
            record = decoded
        } else {
            record = CKRecord(recordType: type, recordID: id)
        }
        record["operationVersion"] = change.version
        record["tombstone"] = (change.payload == nil) as NSNumber
        record["body"] = change.payload as NSData?
        return record
    }

    private static func decode(_ record: CKRecord) throws -> ReaderRemoteRecord {
        guard isCatalogRecord(record), let (kind, key) = decodeID(record.recordID),
              let version = record["operationVersion"] as? String,
              let removed = (record["tombstone"] as? NSNumber)?.boolValue else { throw ReaderFailure.invalidCloudData }
        let payload = removed ? nil : record["body"] as? Data
        guard removed || payload != nil else { throw ReaderFailure.invalidCloudData }
        let id = kind == .book ? String(key.prefix { $0 != ":" }) : key
        let change = ReaderPendingChange(kind: kind, id: id, version: version, payload: payload)
        try ReaderCloudMerge.decode(change)
        guard try change.catalogRecordKey() == key,
              try removed || record.recordType == type(for: change) else { throw ReaderFailure.invalidCloudData }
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
