import CloudKit
import CryptoKit
import Foundation
import Observation
#if os(macOS)
import AppKit
import Security
#elseif os(iOS)
import UIKit
#endif

@MainActor
@Observable
final class ReaderCloudController {
    static let shared = ReaderCloudController()
    static let containerIdentifier = "iCloud.com.synomancer.notebook"
    private static let enabledKey = "readerCloudSyncEnabled"

    private(set) var enabled = UserDefaults.standard.bool(forKey: enabledKey)
    private(set) var isSyncing = false
    private(set) var status: String?
    private(set) var libraryRevision = UUID()
    private(set) var progressRevision = UUID()
    var downloading: Set<String> { Set(downloadTasks.keys.map(\.bookID)) }
    private var session: ReaderCloudSession?
    private var connectionTask: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
    private var retryDelay: TimeInterval = 2
    private var retryNotBefore: ContinuousClock.Instant?
    private var generation = UUID()
    private var accountObserver: (any NSObjectProtocol)?
    private var connecting: Task<ReaderCloudSession, Error>?
    private var downloadTasks: [ReaderBookGeneration: Task<URL, Error>] = [:]
    private var revisionDownloads: [String: Task<URL, Error>] = [:]
    private(set) var downloadingRevisions: Set<String> = []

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
                let result = try await session.synchronize()
                guard generation == token else { return }
                if retryNotBefore.map({ $0 <= .now }) ?? true { resetRetry() }
                if result.cleanupPending {
                    needsAnotherPass = true
                } else if !result.complete, status == nil {
                    status = String(localized: "Some library changes are waiting to synchronize.")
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

    func file(for book: ReaderBook) async throws -> URL {
        do { return try await ReaderLibrary.shared.file(for: book) }
        catch ReaderFailure.missingBook where enabled {
            let scope = book.generation
            if let pending = downloadTasks[scope] { return try await pending.value }
            let token = generation
            let task = Task {
                let session = try await sessionForAccount(token)
                return try await session.download(book)
            }
            downloadTasks[scope] = task
            defer {
                if token == generation {
                    downloadTasks.removeValue(forKey: scope)
                }
            }
            let result = try await task.value
            guard token == generation else { throw ReaderFailure.cloudAccountChanged }
            return result
        }
    }

    func file(for revision: ReaderPDFRevision, library: ReaderLibrary) async throws -> URL {
        do { return try await library.file(for: revision) }
        catch ReaderFailure.missingBook where enabled {
            return try await downloadRevision(revision.id) { try await $0.download(revision) }
        }
    }

    func file(for edition: ReaderDerivedEPUB, library: ReaderLibrary) async throws -> URL {
        do { return try await library.file(for: edition) }
        catch ReaderFailure.missingBook where enabled {
            return try await downloadRevision(edition.id) { try await $0.download(edition) }
        }
    }

    func file(for attachment: ReaderNoteAttachment, library: ReaderLibrary) async throws -> URL {
        do { return try await library.file(for: attachment) }
        catch ReaderNoteAttachmentError.notDownloaded where enabled {
            return try await downloadRevision("note-attachment.\(attachment.id.uuidString)") { try await $0.download(attachment) }
        } catch ReaderNoteAttachmentError.integrity where enabled {
            return try await downloadRevision("note-attachment.\(attachment.id.uuidString)") { try await $0.download(attachment) }
        }
    }

    private func downloadRevision(_ id: String, download: @escaping @MainActor (ReaderCloudSession) async throws -> URL)
        async throws -> URL {
        if let pending = revisionDownloads[id] { return try await pending.value }
        downloadingRevisions.insert(id)
        let token = generation
        let task = Task {
            let session = try await sessionForAccount(token)
            return try await download(session)
        }
        revisionDownloads[id] = task
        defer {
            if token == generation {
                downloadingRevisions.remove(id)
                revisionDownloads.removeValue(forKey: id)
            }
        }
        let result = try await task.value
        guard token == generation else { throw ReaderFailure.cloudAccountChanged }
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        return result
    }

    func downloadForOfflineReading(_ book: ReaderBook) async throws {
        let token = generation
        let library = try await ReaderLibrary.shared.currentLibrary()
        _ = try await file(for: book)
        guard token == generation else { throw ReaderFailure.cloudAccountChanged }
        if let id = book.epubRevisionID {
            guard let edition = try await library.derivedEPUB(id, for: book.generation) else { throw ReaderFailure.cloudFileNotReady }
            _ = try await file(for: edition, library: library)
        }
        if let id = book.pdfRevisionID {
            guard let revision = try await library.pdfRevision(id, for: book.id) else {
                throw ReaderFailure.cloudFileNotReady
            }
            _ = try await file(for: revision, library: library)
        }
    }

    func createLibraryBackup() async throws -> ReaderBackupPackage {
        let token = generation
        let revision = libraryRevision
        let library = ReaderLibrary.shared
        let snapshot = try await library.freezeBackup()
        let package = try await ReaderBackupArchive.create(from: snapshot) { [weak self] file, destination in
            guard let self else { throw CancellationError() }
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
        scheduled?.cancel()
        scheduled = nil
        connectionTask?.cancel()
        connectionTask = nil
        connecting?.cancel()
        connecting = nil
        for task in downloadTasks.values { task.cancel() }
        downloadTasks.removeAll()
        for task in revisionDownloads.values { task.cancel() }
        revisionDownloads.removeAll()
        needsAnotherPass = false
        resetRetry()
        isSyncing = false
        downloadingRevisions = []
        if let session {
            self.session = nil
            Task { await session.stop() }
        }
    }

    private static func accountKey(_ identity: CKRecord.ID, environment: String) -> String {
        let value = "\(Self.containerIdentifier):\(environment):\(identity.recordName)"
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func checkEntitlement() throws {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(
                task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              containers.contains(Self.containerIdentifier)
        else {
            throw ReaderFailure.storage(String(localized: "This build does not have the iCloud library entitlement."))
        }
        #endif
    }
}
