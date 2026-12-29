import CloudKit
import CryptoKit
import Foundation
import Observation
#if os(macOS)
import AppKit
import Security
#elseif os(iOS)
import UIKit
#if targetEnvironment(simulator)
import MachO
#endif
#endif

@MainActor
@Observable
final class ReaderCloudController {
    static let shared = ReaderCloudController()
    static let containerIdentifier = "iCloud.com.synomancer.notebook"
    private static let enabledKey = "readerCloudSyncEnabled"

    private(set) var enabled = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    private(set) var isSyncing = false
    private(set) var status: String?
    private(set) var recordIssues: [ReaderCloudRecordIssue] = []
    private(set) var bookStorageError: String?
    private(set) var bookStorageRevision = UUID()
    private(set) var pendingBookSources = [String]()
    private(set) var sourceSyncIssue: String?
    private var bookStorageReady = false {
        didSet {
            if !bookStorageReady {
                pendingBookSources = []
                sourceSyncIssue = nil
            }
        }
    }
    private(set) var libraryRevision = UUID()
    private(set) var progressRevision = UUID()
    var downloading: Set<String> {
        Set((Array(offlineDownloads.keys) + Array(fileDownloads.keys)).compactMap {
            if $0.account == libraryRevision, case .original(let scope) = $0.file { return scope.bookID }
            return nil
        })
    }
    var downloadingRevisions: Set<String> {
        Set(fileDownloads.keys.compactMap {
            if $0.account == libraryRevision, case .revision(let id) = $0.file { return id }
            return nil
        })
    }
    private var session: ReaderCloudSession?
    private var connectionTask: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
    private var retryDelay: TimeInterval = 2
    private var retryNotBefore: ContinuousClock.Instant?
    private var generation = UUID()
    private var accountObserver: (any NSObjectProtocol)?
    private var connecting: Task<ReaderCloudSession, Error>?
    private struct DownloadKey: Hashable {
        enum File: Hashable {
            case original(ReaderBookGeneration)
            case revision(String)
        }

        let account: UUID
        let file: File
    }

    private var fileDownloads: [DownloadKey: Task<URL, Error>] = [:]
    private var offlineDownloads: [DownloadKey: Task<Void, Error>] = [:]

    private init() {}

    func restore() {
        if accountObserver == nil {
            accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil,
                                                                      queue: .main) { [weak self] _ in
                Task { @MainActor in
                    await self?.accountChanged()
                }
            }
        }
        if enabled { syncNow() }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        status = nil
        if enabled {
            restore()
        } else {
            disconnect()
        }
    }

    func requestSync() {
        progressRevision = UUID()
        guard enabled else { return }
        if connectionTask != nil {
            needsAnotherPass = true
            return
        }
        let debounce = ContinuousClock.now + .milliseconds(700)
        scheduleSync(at: max(debounce, retryNotBefore ?? debounce))
    }

    private func scheduleSync(at deadline: ContinuousClock.Instant) {
        scheduled?.cancel()
        scheduled = Task {
            do {
                try await Task.sleep(until: deadline)
                try Task.checkCancellation()
                syncNow()
            } catch {}
        }
    }

    private var needsAnotherPass = false

    func syncNow() {
        guard enabled, connectionTask == nil else { return }
        if let deadline = retryNotBefore, deadline > .now {
            scheduleSync(at: deadline)
            return
        }
        scheduled?.cancel()
        scheduled = nil
        isSyncing = true
        status = nil
        let token = generation
        connectionTask = Task {
            var nextLegacyAssetAttempt: Date?
            do {
                let session = try await sessionForAccount(token)
                await prepareBookStorage(account: session.account, token: token)
                guard generation == token else { return }
                if bookStorageReady {
                    do {
                        let paths = try await ReaderLibrary.shared.syncBookSources(account: session.account)
                        guard generation == token else { return }
                        pendingBookSources = paths
                        sourceSyncIssue = nil
                    } catch {
                        guard generation == token else { return }
                        sourceSyncIssue = error.localizedDescription
                    }
                }
                let result = try await session.synchronize()
                guard generation == token else { return }
                if retryNotBefore.map({ $0 <= .now }) ?? true { resetRetry() }
                if result.cleanupPending {
                    needsAnotherPass = true
                } else if !result.complete, status == nil {
                    status = String(appLocalized: "Some library changes are waiting to synchronize.")
                }
                if result.continueOriginalUploads { needsAnotherPass = true }
                nextLegacyAssetAttempt = result.nextLegacyAssetAttempt
            } catch {
                guard generation == token else { return }
                status = error.localizedDescription
                recordRetry(for: error)
            }
            guard generation == token else { return }
            progressRevision = UUID()
            isSyncing = false
            connectionTask = nil
            if needsAnotherPass {
                needsAnotherPass = false
                requestSync()
            } else if let deadline = retryNotBefore {
                scheduleSync(at: deadline)
            } else if let nextLegacyAssetAttempt {
                let wait = max(0.7, nextLegacyAssetAttempt.timeIntervalSinceNow)
                scheduleSync(at: .now + .seconds(wait))
            }
        }
    }

    private func prepareBookStorage(account: String, token: UUID) async {
        guard generation == token, !bookStorageReady else { return }
        let identifier = Self.containerIdentifier
        let container = await Task.detached(priority: .utility) {
            FileManager.default.url(forUbiquityContainerIdentifier: identifier)
        }.value
        guard generation == token, !Task.isCancelled else { return }
        do {
            guard let container else {
                throw ReaderFailure.storage(String(appLocalized: "Turn on iCloud Drive for Synomancer to sync book files."))
            }
            try await ReaderLibrary.shared.useICloudBookDirectory(in: container, account: account)
            guard generation == token else { return }
            bookStorageReady = true
            bookStorageError = nil
            bookStorageRevision = UUID()
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        } catch {
            guard generation == token else { return }
            bookStorageError = error.localizedDescription
        }
    }

    private func recordRetry(for error: Error) {
        guard let wait = ReaderCloudRetry.delay(for: error, minimum: retryDelay) else {
            resetRetry()
            return
        }
        let deadline = ContinuousClock.now + .seconds(wait)
        retryNotBefore = max(retryNotBefore ?? deadline, deadline)
        retryDelay = min(retryDelay * 2, 60)
    }

    private func resetRetry() {
        retryNotBefore = nil
        retryDelay = 2
    }

    func file(for book: ReaderBook, library: ReaderLibrary, account: UUID) async throws -> URL {
        try await readingFile(.original(book.generation), account: account) {
            do { return try await library.originalForReading(book) }
            catch ReaderFailure.missingBook {
                guard try await library.hasCloudAsset(book, revision: false) else { throw ReaderBookFolder.Failure.fileUnavailable }
                throw ReaderFailure.missingBook
            }
        } download: {
            try await $0.download(book)
        }
    }

    func file(for revision: ReaderPDFRevision, library: ReaderLibrary, account: UUID? = nil) async throws -> URL {
        try await readingFile(.revision(revision.id), account: account ?? libraryRevision) {
            if revision.folderBacked == true,
               let url = try await library.synchronizedFolderRevision(revision.id,
                   for: .init(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)) { return url }
            do { return try await library.file(for: revision) }
            catch ReaderFailure.missingBook {
                guard revision.folderBacked != true, try await library.isPDFRevisionOnCloud(revision.id) else { throw ReaderBookFolder.Failure.fileUnavailable }
                throw ReaderFailure.missingBook
            }
        } download: {
            try await $0.download(revision)
        }
    }

    func file(for edition: ReaderDerivedEPUB, library: ReaderLibrary, account: UUID? = nil) async throws -> URL {
        try await readingFile(.revision(edition.id), account: account ?? libraryRevision) {
            if edition.folderBacked == true,
               let url = try await library.synchronizedFolderRevision(edition.id, for: edition.generation) { return url }
            do { return try await library.file(for: edition) }
            catch ReaderFailure.missingBook {
                guard edition.folderBacked != true, try await library.isEPUBRevisionOnCloud(edition.id) else { throw ReaderBookFolder.Failure.fileUnavailable }
                throw ReaderFailure.missingBook
            }
        } download: {
            try await $0.download(edition)
        }
    }

    func file(for attachment: ReaderNoteAttachment, library: ReaderLibrary) async throws -> URL {
        try await readingFile(.revision("note-attachment.\(attachment.id.uuidString)"), account: libraryRevision) {
            try await library.file(for: attachment)
        } download: {
            try await $0.download(attachment)
        }
    }

    func download(_ request: ReaderLibrary.OfflineFile, library: ReaderLibrary, account: UUID) async throws {
        switch request {
        case .original(let book): _ = try await file(for: book, library: library, account: account)
        case .pdf(let revision): _ = try await file(for: revision, library: library, account: account)
        case .epub(let edition): _ = try await file(for: edition, library: library, account: account)
        }
    }

    func refreshCitationCatalog(account: UUID) async throws {
        guard account == libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        guard enabled else { return }
        let token = generation
        let session = try await sessionForAccount(token)
        try checkDownload(token, account: account)
        try await session.refreshCitationCatalog()
        try checkDownload(token, account: account)
    }

    private func readingFile(_ fileID: DownloadKey.File, account: UUID, local: () async throws -> URL,
                             download: @escaping @MainActor (ReaderCloudSession) async throws -> URL) async throws -> URL {
        let token = generation
        guard account == libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        let file: URL
        do { file = try await local() }
        catch {
            guard enabled else { throw error }
            switch error {
            case ReaderFailure.missingBook, ReaderNoteAttachmentError.notDownloaded, ReaderNoteAttachmentError.integrity:
                return try await downloadFile(.init(account: account, file: fileID), token: token, download: download)
            default:
                throw error
            }
        }
        try Task.checkCancellation()
        guard account == libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        return file
    }

    private func downloadFile(_ key: DownloadKey, token: UUID,
                              download: @escaping @MainActor (ReaderCloudSession) async throws -> URL) async throws -> URL {
        try checkDownload(token, account: key.account)
        if let pending = fileDownloads[key] {
            let file = try await pending.value
            try checkDownload(token, account: key.account)
            return file
        }
        let task = Task {
            let session = try await sessionForAccount(token)
            try checkDownload(token, account: key.account)
            return try await download(session)
        }
        fileDownloads[key] = task
        defer {
            if generation == token {
                fileDownloads.removeValue(forKey: key)
                // An interrupted transfer may leave a removable download checkpoint.
                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            }
        }
        let file = try await task.value
        try checkDownload(token, account: key.account)
        return file
    }

    func downloadForOfflineReading(_ book: ReaderBook, library: ReaderLibrary, account: UUID) async throws {
        let scope = book.generation
        let key = DownloadKey(account: account, file: .original(scope))
        let token = generation
        try checkDownload(token, account: account)
        if let pending = offlineDownloads[key] {
            try await pending.value
            try checkDownload(token, account: account)
            return
        }
        let task = Task {
            try await library.prepareOfflineReading(scope) { [self] request in
                try await checkDownload(token, account: account)
                try await download(request, library: library, account: account)
            }
        }
        offlineDownloads[key] = task
        defer { if generation == token { offlineDownloads.removeValue(forKey: key) } }
        try await task.value
        try checkDownload(token, account: account)
    }

    private func checkDownload(_ token: UUID, account: UUID) throws {
        try Task.checkCancellation()
        guard generation == token, libraryRevision == account, enabled else { throw ReaderFailure.cloudAccountChanged }
    }

    func createLibraryBackup() async throws -> ReaderBackupPackage {
        let token = generation
        let revision = libraryRevision
        let library = ReaderLibrary.shared
        let snapshot = try await library.freezeBackup()
        let books = Dictionary(uniqueKeysWithValues: snapshot.catalog.books.map { ($0.id, $0) })
        let package = try await ReaderBackupArchive.create(from: snapshot) { [weak self] file, destination in
            guard let self else { throw CancellationError() }
            if let book = books[file.fingerprint], try await library.copyLinkedOriginalForBackup(book, to: destination) {
                return
            }
            for pdf in snapshot.catalog.revisions where pdf.file == file {
                if try await library.copyLinkedRevisionForBackup(pdf, to: destination) { return }
            }
            for edition in snapshot.catalog.editions where edition.file == file {
                if try await library.copyLinkedEditionForBackup(edition, to: destination) { return }
            }
            let attachments = snapshot.catalog.attachments.filter { $0.file == file }
            try await self.downloadBackupFile(file, scopes: snapshot.catalog.scopes(for: file), attachments: attachments,
                                              to: destination, token: token, revision: revision)
        }
        guard try await library.backupIsForCurrentLibrary(snapshot), generation == token, libraryRevision == revision
        else { throw ReaderFailure.cloudAccountChanged }
        return package
    }

    private func downloadBackupFile(_ file: ReaderFileIdentity, scopes: [ReaderBookGeneration], attachments: [ReaderNoteAttachment],
                                    to destination: URL,
                                    token: UUID, revision: UUID) async throws {
        guard generation == token, libraryRevision == revision else { throw ReaderFailure.cloudAccountChanged }
        guard enabled else { throw ReaderFailure.missingBook }
        let session = try await sessionForAccount(token)
        guard generation == token, libraryRevision == revision else { throw ReaderFailure.cloudAccountChanged }
        do {
            try await session.downloadBackupFile(file, scopes: scopes, to: destination)
        } catch ReaderFailure.cloudFileNotReady {
            var found = false
            for attachment in attachments {
                do {
                    try await session.downloadNoteAttachment(attachment, to: destination)
                    found = true
                    break
                } catch ReaderFailure.cloudFileNotReady {}
            }
            guard found else { throw ReaderFailure.cloudFileNotReady }
        }
        guard generation == token, libraryRevision == revision else { throw ReaderFailure.cloudAccountChanged }
    }

    private func sessionForAccount(_ token: UUID) async throws -> ReaderCloudSession {
        guard generation == token, enabled, !Task.isCancelled else { throw ReaderFailure.cloudAccountChanged }
        if let session { return session }
        if let connecting { return try await connecting.value }
        let task = Task { try await connect(token) }
        connecting = task
        defer { if token == generation { connecting = nil } }
        return try await task.value
    }

    private func connect(_ token: UUID) async throws -> ReaderCloudSession {
        if let session { return session }
        try checkEntitlement()
        let container = CKContainer(identifier: Self.containerIdentifier)
        let accountStatus = try await container.accountStatus()
        if accountStatus == .temporarilyUnavailable { throw CKError(.accountTemporarilyUnavailable) }
        guard accountStatus == .available else {
            if accountStatus == .noAccount || accountStatus == .restricted,
               token == generation, await ReaderLibrary.shared.activeCloudPartition() != nil {
                await ReaderLibrary.shared.detachCloudPartition()
                libraryRevision = UUID()
                progressRevision = UUID()
                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            }
            throw ReaderFailure.unavailableCloudAccount
        }
        let identity = try await container.userRecordID()
        guard generation == token, enabled, !Task.isCancelled else { throw ReaderFailure.cloudAccountChanged }
        let environment = Bundle.main.object(forInfoDictionaryKey: "ReaderCloudEnvironment") as? String ?? "Development"
        let key = Self.accountKey(identity, environment: environment)
        let previous = await ReaderLibrary.shared.activeCloudPartition()
        let library = try await ReaderLibrary.shared.activateCloudPartition(key)
        guard generation == token, enabled, !Task.isCancelled else { throw ReaderFailure.cloudAccountChanged }
        if previous != key {
            libraryRevision = UUID()
            progressRevision = UUID()
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        }
        #if os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #elseif os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
        let session = ReaderCloudSession(
            library: library, account: key, assets: ReaderCloudAssets(container: container, identity: identity)
        ) { [weak self] event in
            await self?.receive(event, token: token)
        }
        self.session = session
        return session
    }

    private func receive(_ event: ReaderCloudEvent, token: UUID) {
        guard token == generation else { return }
        switch event {
        case .libraryChanged:
            progressRevision = UUID()
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        case .progressChanged:
            progressRevision = UUID()
        case .legacyAssetQueued:
            requestSync()
        case .catalogRetryNeeded(let error):
            if ReaderCloudRetry.delay(for: error, minimum: 0) != nil { recordRetry(for: error) }
            requestSync()
        case .report(let description):
            status = description
        case .recordIssue(let issue):
            recordIssues.removeAll { $0.stage == issue.stage && $0.recordName == issue.recordName }
            recordIssues.insert(issue, at: 0)
            if recordIssues.count > 20 { recordIssues.removeLast() }
        case .accountChanged:
            Task { await accountChanged() }
        }
    }

    private func accountChanged() async {
        disconnect()
        status = nil
        await ReaderLibrary.shared.detachCloudPartition()
        libraryRevision = UUID()
        progressRevision = UUID()
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        if enabled { requestSync() }
    }

    private func disconnect() {
        generation = UUID()
        recordIssues = []
        bookStorageReady = false
        bookStorageError = nil
        scheduled?.cancel()
        scheduled = nil
        connectionTask?.cancel()
        connectionTask = nil
        connecting?.cancel()
        connecting = nil
        for task in offlineDownloads.values { task.cancel() }
        offlineDownloads.removeAll()
        for task in fileDownloads.values { task.cancel() }
        fileDownloads.removeAll()
        needsAnotherPass = false
        resetRetry()
        isSyncing = false
        if let session {
            self.session = nil
            Task { await session.stop() }
        }
    }

    private static func accountKey(_ identity: CKRecord.ID, environment: String) -> String {
        let value = "\(Self.containerIdentifier):\(environment):\(identity.recordName)"
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func checkEntitlement() throws {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              containers.contains(Self.containerIdentifier)
        else {
            throw ReaderFailure.storage(String(appLocalized: "This build does not have the iCloud library entitlement."))
        }
        #elseif os(iOS) && targetEnvironment(simulator)
        // CKContainer can trap before accountStatus() on a simulator without
        // the simulated entitlements embedded in the main executable.
        guard Self.simulatorHasCloudKit else {
            throw ReaderFailure.storage(String(appLocalized: "This build does not have the iCloud library entitlement."))
        }
        #endif
    }

    #if os(iOS) && targetEnvironment(simulator)
    private static let simulatorHasCloudKit: Bool = {
        guard let header = _dyld_get_image_header(0), header.pointee.magic == MH_MAGIC_64 else { return false }
        var length: UInt = 0
        let image = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
        let section = getsectiondata(image, "__TEXT", "__entitlements", &length)
        guard let section, length > 0, length <= 1 << 20,
              let values = try? PropertyListSerialization.propertyList(
                from: Data(bytes: section, count: Int(length)), options: .init(), format: nil) as? [String: Any],
              let services = values["com.apple.developer.icloud-services"] as? [String],
              let containers = values["com.apple.developer.icloud-container-identifiers"] as? [String]
        else { return false }
        return services.contains("CloudKit") && containers.contains(containerIdentifier)
    }()
    #endif
}
