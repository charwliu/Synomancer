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
    static let containerIdentifier = "iCloud.xyz.vixal.Synomancer.Reader"
    private static let enabledKey = "readerCloudSyncEnabled"

    private(set) var enabled = UserDefaults.standard.bool(forKey: enabledKey)
    private(set) var isSyncing = false
    private(set) var status: String?
    private(set) var lastSuccess: Date?
    private(set) var libraryRevision = UUID()
    private(set) var downloading: Set<String> = []
    private var session: ReaderCloudSession?
    private var connectionTask: Task<Void, Never>?
    private var scheduled: Task<Void, Never>?
    private var generation = UUID()
    private var accountObserver: (any NSObjectProtocol)?
    private var connecting: Task<ReaderCloudSession, Error>?
    private var downloadTasks: [String: Task<URL, Error>] = [:]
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
        if enabled { requestSync() }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        status = nil
        if enabled {
            restore()
            syncNow()
        } else {
            disconnect()
        }
    }

    func requestSync() {
        guard enabled else { return }
        scheduled?.cancel()
        if connectionTask != nil {
            needsAnotherPass = true
            return
        }
        scheduled = Task {
            do {
                try await Task.sleep(for: .milliseconds(700))
                try Task.checkCancellation()
                syncNow()
            } catch {}
        }
    }

    private var needsAnotherPass = false

    func syncNow() {
        guard enabled, connectionTask == nil else { return }
        scheduled?.cancel()
        scheduled = nil
        isSyncing = true
        status = nil
        let token = generation
        connectionTask = Task {
            do {
                let session = try await sessionForAccount(token)
                let sentAll = try await session.synchronize()
                guard generation == token else { return }
                if sentAll {
                    lastSuccess = Date()
                } else {
                    status = String(localized: "Some library changes are waiting to synchronize.")
                }
            } catch {
                guard generation == token else { return }
                status = error.localizedDescription
            }
            guard generation == token else { return }
            isSyncing = false
            connectionTask = nil
            if needsAnotherPass {
                needsAnotherPass = false
                requestSync()
            }
        }
    }

    func file(for book: ReaderBook) async throws -> URL {
        do { return try await ReaderLibrary.shared.file(for: book) }
        catch ReaderFailure.missingBook where enabled {
            if let pending = downloadTasks[book.id] { return try await pending.value }
            downloading.insert(book.id)
            let token = generation
            let task = Task {
                let session = try await sessionForAccount(token)
                return try await session.download(book)
            }
            downloadTasks[book.id] = task
            defer {
                if token == generation {
                    downloading.remove(book.id)
                    downloadTasks.removeValue(forKey: book.id)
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
            if let pending = revisionDownloads[revision.id] { return try await pending.value }
            downloadingRevisions.insert(revision.id)
            let token = generation
            let task = Task {
                let session = try await sessionForAccount(token)
                return try await session.download(revision)
            }
            revisionDownloads[revision.id] = task
            defer {
                if token == generation {
                    downloadingRevisions.remove(revision.id)
                    revisionDownloads.removeValue(forKey: revision.id)
                }
            }
            let result = try await task.value
            guard token == generation else { throw ReaderFailure.cloudAccountChanged }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            return result
        }
    }

    func downloadForOfflineReading(_ book: ReaderBook) async throws {
        let token = generation
        let library = try await ReaderLibrary.shared.currentLibrary()
        _ = try await file(for: book)
        guard token == generation else { throw ReaderFailure.cloudAccountChanged }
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
            try await self.downloadBackupFile(file, to: destination, token: token, revision: revision)
        }
        guard try await library.backupIsForCurrentLibrary(snapshot), generation == token, libraryRevision == revision
        else { throw ReaderFailure.cloudAccountChanged }
        return package
    }

    private func downloadBackupFile(_ file: ReaderFileIdentity, to destination: URL, token: UUID, revision: UUID)
        async throws {
        guard generation == token, libraryRevision == revision else { throw ReaderFailure.cloudAccountChanged }
        guard enabled else { throw ReaderFailure.missingBook }
        let session = try await sessionForAccount(token)
        guard generation == token, libraryRevision == revision else { throw ReaderFailure.cloudAccountChanged }
        try await session.downloadBackupFile(file, to: destination)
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
        guard accountStatus == .available else {
            if accountStatus == .noAccount || accountStatus == .restricted,
               token == generation, await ReaderLibrary.shared.activeCloudPartition() != nil {
                await ReaderLibrary.shared.detachCloudPartition()
                libraryRevision = UUID()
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
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        case .report(let description):
            status = description
        case .accountChanged:
            Task { await accountChanged() }
        }
    }

    private func accountChanged() async {
        disconnect()
        await ReaderLibrary.shared.detachCloudPartition()
        libraryRevision = UUID()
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
        isSyncing = false
        lastSuccess = nil
        downloading = []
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
