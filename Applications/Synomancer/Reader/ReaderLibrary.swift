import CloudKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
@_spi(PDFRendering) import class GraphicsCore.RasterPixels
@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) import class PDFRenderer.PDFMetalDocument
import Synchronization
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

final class ReaderImportSource: Sendable {
    let url: URL
    private let scoped: Bool
    private let folderAccess: ReaderImportSource?

    convenience init(_ url: URL) {
        self.init(url, folderAccess: nil)
    }

    init(_ url: URL, folderAccess: ReaderImportSource?) {
        self.url = url
        self.folderAccess = folderAccess
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    fileprivate func coordinatedRead<Value: Sendable>(
        queue: OperationQueue = ReaderImportRead.queue,
        _ read: @escaping @Sendable (URL, () throws -> Void) throws -> Value
    ) async throws -> Value {
        let operation = ReaderImportRead()
        let intent = NSFileAccessIntent.readingIntent(with: url, options: .withoutChanges)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                operation.coordinator.coordinate(with: [intent], queue: queue) { error in
                    // Keep the original security scope through the end of file coordination.
                    defer { withExtendedLifetime(self) {} }
                    continuation.resume(with: Result {
                        try operation.checkCancellation()
                        if let error { throw error }
                        let value = try read(intent.url, operation.checkCancellation)
                        try operation.checkCancellation()
                        return value
                    })
                }
                if Task.isCancelled { operation.cancel() }
            }
        } onCancel: {
            operation.cancel()
        }
    }
}

struct ReaderDirectBook: Sendable {
    let id: String
    let book: ReaderBook
    let source: ReaderImportSource
    let library: ReaderLibrary
}

// Registration happens once and Foundation permits cancellation from any thread.
private final class ReaderImportRead: @unchecked Sendable {
    static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        return queue
    }()

    let coordinator = NSFileCoordinator()
    private let cancelled = Mutex(false)

    func cancel() {
        cancelled.withLock { $0 = true }
        coordinator.cancel()
    }

    func checkCancellation() throws {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
    }
}

actor ReaderLibrary {
    static let shared = ReaderLibrary()
    static let maximumBookSize: Int64 = 2 * 1024 * 1024 * 1024
    private static let partitionKey = "readerActiveCloudPartition"
    private static let adoptionKey = "readerOfflineLibraryAdopted"
    private let customRoot: URL?
    private nonisolated let directSource: ReaderImportSource?
    private let directFingerprint: String?
    private var partition: String?
    static let partitionChanged = Notification.Name("Synomancer.ReaderPartitionChanged")
    private var indexingKnowledge = Set<String>()
    private var resumingClosedFiles = false
    // Windows sharing this partition reuse the same scoped database and file
    // access caches. An outstanding task may still hold the previous account.
    private weak var scopedLibrary: ReaderLibrary?
    private var partitionRevision = UUID() {
        didSet {
            scopedLibrary = nil
            bookFolders.removeAll()
            folderPreviews.removeAll()
            folderCovers.removeAllObjects()
            verifiedFiles.removeAll()
            mismatchedFiles.removeAll()
            NotificationCenter.default.post(name: Self.partitionChanged, object: nil)
        }
    }
    private var database: ReaderDatabase?
    private var changingWorkDirectory = false
    private struct FolderPreview {
        let grant: UUID
        let scope: ReaderBookFolder.ListingScope
        let listing: ReaderBookFolder.Listing
    }
    private var folderPreviews = [FolderPreview]()

    private struct FolderAccess: Sendable {
        let grant = UUID()
        let bookmark: Data
        let access: ReaderImportSource
        let location: String
        let siblingInbox: URL?

        func file(_ path: String) throws -> URL {
            try ReaderBookFolder.file(path, in: access.url, siblingInbox: siblingInbox)
        }
    }
    private var bookFolders = [String: FolderAccess]()
    private var verifiedFiles = [URL: VerifiedFile]()
    private var mismatchedFiles = [URL: VerifiedFile]()

    // Include ctime for same-size rewrites that restore the previous modification date.
    struct FileStamp: Codable, Equatable, Sendable {
        let identity: ReaderBookFolder.FileIdentity
        let changed: Int
        let nanos: Int

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  FileManager.default.isReadableFile(atPath: url.path) else { throw ReaderBookFolder.Failure.fileUnavailable }
            identity = ReaderBookFolder.FileIdentity(info: info)
            changed = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    private struct VerifiedFile: Codable, Equatable, Sendable {
        let fingerprint: String
        let metadata: FileStamp

        init(_ url: URL, _ file: ReaderFileIdentity) throws {
            metadata = try FileStamp(url)
            guard metadata.identity.bytes == file.bytes else { throw ReaderBookFolder.Failure.fileChanged }
            fingerprint = file.fingerprint
        }
    }

    // Only trust a persistent stamp on local storage with stable file identifiers.
    private func canPersistVerification(_ url: URL, _ stamp: VerifiedFile) -> Bool {
        guard stamp.metadata.identity.inode != 0, stamp.metadata.changed > 0,
              let volume = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .volumeSupportsPersistentIDsKey])
        else { return false }
        return volume.volumeIsLocal == true && volume.volumeSupportsPersistentIDs == true
    }

    private func isVerified(_ url: URL, _ stamp: VerifiedFile) -> Bool {
        guard !ReaderBookFolder.placeholder(url) else { return false }
        if verifiedFiles[url] == stamp { return true }
        guard canPersistVerification(url, stamp),
              let data = try? database?.verificationStamp(for: url.path),
              let stored = try? JSONDecoder().decode(VerifiedFile.self, from: data),
              stored == stamp else { return false }
        verifiedFiles[url] = stamp
        return true
    }

    private func rememberVerification(_ url: URL, _ stamp: VerifiedFile) {
        verifiedFiles[url] = stamp
        mismatchedFiles[url] = nil
        guard canPersistVerification(url, stamp), let data = try? JSONEncoder().encode(stamp) else { return }
        try? database?.saveVerificationStamp(data, for: url.path)
    }

    private func verifyForReading(_ url: URL, _ identity: ReaderFileIdentity) throws {
        try Task.checkCancellation()
        guard identity.isValid else { throw ReaderBookFolder.Failure.fileChanged }
        // FileStamp rejects missing files and symlinks with the library's availability error.
        let stamp = try VerifiedFile(url, identity)
        if isVerified(url, stamp) { return }
        try Self.verifyBookFile(url, identity)
        guard try VerifiedFile(url, identity) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
        rememberVerification(url, stamp)
    }

    private final class FolderCover {
        let stamp: FileStamp
        let grant: UUID?
        let data: Data

        init(stamp: FileStamp, grant: UUID?, data: Data) {
            self.stamp = stamp
            self.grant = grant
            self.data = data
        }
    }

    private let folderCovers: NSCache<NSURL, FolderCover> = {
        let cache = NSCache<NSURL, FolderCover>()
        cache.countLimit = 256
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    #if READER_LIBRARY_TESTS
    private(set) var folderCoverReads = 0
    private(set) var candidateHashes = 0
    static let verificationHashCount = Mutex(0)
    #endif

    init(root: URL? = nil) {
        customRoot = root
        directSource = nil
        directFingerprint = nil
        if root == nil, let saved = UserDefaults.standard.string(forKey: Self.partitionKey),
           ReaderCloudMerge.isFingerprint(saved) {
            partition = saved
        }
    }

    private init(root: URL, directSource: ReaderImportSource, fingerprint: String) {
        customRoot = root
        self.directSource = directSource
        directFingerprint = fingerprint
    }

    nonisolated var opensExternalFile: Bool { directSource != nil }

    private static func directStorage(_ storage: URL?) throws -> URL {
        try storage ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true).appending(path: "Synomancer/Direct Reading", directoryHint: .isDirectory)
    }

    private static func directKey(_ source: ReaderImportSource) -> String {
        let path = source.url.standardizedFileURL.resolvingSymlinksInPath().path
        return SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    #if os(macOS)
    // Save As forks only the reachable PDF edits. Keep the immutable input and
    // revision files local, never in the exported PDF or linked to the old store.
    func openSavedPDF(_ source: ReaderImportSource, output: Data, book: ReaderBook, revisionID: String?,
                      history: ReaderPDFEditHistory, storage: URL? = nil) async throws -> ReaderDirectBook {
        guard !history.undo.isEmpty || !history.redo.isEmpty else {
            return try await Self.openDirect(source, storage: storage)
        }
        var current = try offlineBook(book.generation, partition: partitionRevision)
        guard current.pdfRevisionID == revisionID, current.format == .pdf else { throw ReaderFailure.pdfRevisionChanged }
        let key = Self.directKey(source)
        let base = try Self.directStorage(storage)
        let folder = base.appending(path: key, directoryHint: .isDirectory)
        let branch = UUID()
        let directory = Self.branchDirectory(base, key, branch)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        var published = false
        defer { if !published { try? manager.removeItem(at: directory) } }
        let saves = directory.appending(path: "PDF Saves/\(current.generation.originalFilenameStem)")
        let files = directory.appending(path: "PDF Revisions")
        try manager.createDirectory(at: saves, withIntermediateDirectories: true)
        try manager.createDirectory(at: files, withIntermediateDirectories: true)
        let original = ReaderFileIdentity(current)
        let input = saves.appending(path: "original.pdf")
        try manager.copyItem(at: file(for: current), to: input)
        try Self.verifyBookFile(input, original)
        var pending = history.undo.compactMap(\.revisionID) + history.redo.compactMap(\.revisionID)
        if let revisionID { pending.append(revisionID) }
        var seen = Set<String>()
        var revisions = [ReaderPDFRevision]()
        var embedded = Set<String>()
        while let id = pending.popLast() {
            try Task.checkCancellation()
            guard seen.insert(id).inserted else { continue }
            guard var item = try pdfRevision(id, for: current.id), item.retired != true else {
                throw ReaderFailure.missingBook
            }
            let target = files.appending(path: item.file.fingerprint + ".pdf")
            if !manager.fileExists(atPath: target.path) {
                try manager.copyItem(at: file(for: item), to: target)
                try Self.verifyBookFile(target, item.file)
            }
            item.folderBacked = nil
            revisions.append(item)
            if let parent = item.parentID { pending.append(parent) }
            embedded.formUnion((item.embeddedAnnotations ?? []).map(\.id))
        }
        let database = try store()
        let encoder = JSONEncoder()
        current.title = source.url.deletingPathExtension().lastPathComponent
        current.pdfImportName = source.url.lastPathComponent
        current.originalFileUploaded = nil
        current.previousPDFOriginal = nil
        current.supersededByPDFOriginal = nil
        current.promotedPDFRevisionID = nil
        var records = [ReaderBackupRecord]()
        for mark in try pdfMarks(for: current.generation, database: database) {
            embedded.remove(mark.id)
            records.append(.init(kind: .pdfMark, id: mark.id, payload: try encoder.encode(mark),
                                 annotationVersion: try database.pdfAnnotationVersion(mark.id)))
        }
        // A deleted annotation embedded in an older revision must stay deleted on undo.
        for id in embedded {
            guard let version = try database.pdfAnnotationVersion(id) else { continue }
            records.append(.init(kind: .pdfMark, id: id, payload: Data(),
                                 annotationVersion: version, annotationDeleted: true))
        }
        try Self.seedPDFBranch(at: directory, book: current, revisions: revisions, marks: records)
        let identity = Self.pdfIdentity(output)
        try Self.verifyBookFile(source.url, identity)
        let record = PDFWriteback(revisionID: revisionID, original: original, output: identity)
        try encoder.encode(record).write(to: saves.appending(path: "saved.json"), options: .atomic)
        try encoder.encode(branch).write(to: folder.appending(path: "PDF Branch.json"), options: .atomic)
        published = true
        let library = ReaderLibrary(root: directory, directSource: source, fingerprint: current.id)
        return ReaderDirectBook(id: "file:\(key)", book: current, source: source, library: library)
    }

    private static func seedPDFBranch(at directory: URL, book: ReaderBook, revisions: [ReaderPDFRevision],
                                      marks: [ReaderBackupRecord]) throws {
        let destination = try ReaderDatabase(url: directory.appending(path: "Library.sqlite"))
        try destination.transaction {
            try destination.save(book, kind: .book, id: book.id)
            for item in revisions { try destination.save(item, kind: .pdfRevision, id: item.id) }
            for record in marks { try destination.restorePDFAnnotation(record, current: nil, replacing: false) }
        }
    }

    private static func branchDirectory(_ base: URL, _ key: String, _ branch: UUID) -> URL {
        let hash = SHA256.hash(data: Data((key + branch.uuidString).utf8))
        return base.appending(path: hash.map { String(format: "%02x", $0) }.joined(), directoryHint: .isDirectory)
    }
    #endif


    static func openDirect(_ source: ReaderImportSource, storage: URL? = nil) async throws -> ReaderDirectBook {
        do {
            let (file, fingerprint, size) = try await source.coordinatedRead { file, checkCancellation in
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ReaderFailure.invalidFormat
                }
                let (fingerprint, size) = try Self.hashBookFile(file, checkCancellation: checkCancellation)
                return (file, fingerprint, size)
            }
            let base = try directStorage(storage)
            let fileKey = directKey(source)
            let directory = base.appending(path: fileKey, directoryHint: .isDirectory)
            // Reuse the original catalog identity after an in-place save.
            var catalogs = [directory]
            #if os(macOS)
            if let data = try? Data(contentsOf: directory.appending(path: "PDF Branch.json")),
               let branch = try? JSONDecoder().decode(UUID.self, from: data) {
                catalogs.insert(branchDirectory(base, fileKey, branch), at: 0)
            }
            #endif
            for directory in catalogs where file.pathExtension.lowercased() == "pdf" {
                guard let entries = try? FileManager.default.contentsOfDirectory(
                    at: directory.appending(path: "PDF Saves"), includingPropertiesForKeys: nil) else { continue }
                for entry in entries {
                    guard let data = try? Data(contentsOf: entry.appending(path: "saved.json")),
                          let saved = try? JSONDecoder().decode(PDFWriteback.self, from: data),
                          saved.output == ReaderFileIdentity(fingerprint: fingerprint, bytes: size),
                          saved.original.isValid else { continue }
                    let library = ReaderLibrary(root: directory, directSource: source, fingerprint: saved.original.fingerprint)
                    if let book = try await library.directSavedBook(saved.original), entry.lastPathComponent == book.generation.originalFilenameStem {
                        return ReaderDirectBook(id: "file:\(fileKey)", book: book, source: source, library: library)
                    }
                }
            }
            let library = ReaderLibrary(root: directory, directSource: source, fingerprint: fingerprint)
            let book = try await library.catalogDirectBook(at: file, fingerprint: fingerprint, size: size)
            return ReaderDirectBook(id: "file:\(fileKey)", book: book, source: source, library: library)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ReaderFailure.importFailure(from: error)
        }
    }

    private func directSavedBook(_ identity: ReaderFileIdentity) throws -> ReaderBook? {
        guard let book = try store().read(.book, id: identity.fingerprint, as: ReaderBook.self),
              book.removedAt == nil, ReaderFileIdentity(book) == identity else { return nil }
        return book
    }

    private func catalogDirectBook(at file: URL, fingerprint: String, size: Int64) async throws -> ReaderBook {
        if let book = try store().read(.book, id: fingerprint, as: ReaderBook.self), book.bytes == size {
            return book
        }
        return try await catalogBook(at: file, filename: file.lastPathComponent, fingerprint: fingerprint,
                                     size: size, partition: partitionRevision)
    }

    func activateCloudPartition(_ key: String) throws -> ReaderLibrary {
        try Task.checkCancellation()
        guard customRoot == nil, ReaderCloudMerge.isFingerprint(key) else { throw ReaderFailure.invalidCloudData }
        let defaults = UserDefaults.standard
        let base = try baseRoot()
        let target = base.appending(path: "Accounts/\(key)", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !defaults.bool(forKey: Self.adoptionKey) {
                try migrateLocalLibrary(from: base, into: target)
            } else {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            }
        }
        defaults.set(true, forKey: Self.adoptionKey)
        try Task.checkCancellation()
        if partition != key {
            database = nil
            partition = key
            partitionRevision = UUID()
            defaults.set(key, forKey: Self.partitionKey)
        }
        return ReaderLibrary(root: target)
    }

    func detachCloudPartition() {
        guard customRoot == nil else { return }
        database = nil
        partition = nil
        partitionRevision = UUID()
        UserDefaults.standard.removeObject(forKey: Self.partitionKey)
    }

    func researchLocation() throws -> (url: URL, scope: UUID) {
        (try root().appending(path: "OfflineResearch.sqlite"), partitionRevision)
    }

    func saveResearchNote(scope: UUID, note: UUID, revision: UUID, title: String, body: Data,
                          target: ReaderNoteRevision? = nil) throws {
        guard partitionRevision == scope else { throw ReaderFailure.cloudAccountChanged }
        if body.count > ReaderNoteRevision.maximumBodyBytes, target == nil {
            try saveLongReport(note: note, revision: revision, title: title, body: body)
            return
        }
        if let target {
            guard target.noteID == note, target.title == title, !target.isPrivate,
                  body.starts(with: target.source + Data("\n\n".utf8)),
                  ReaderAIAnswer.unclosedCodeFence(in: target.markdown) == nil else { throw ReaderNoteError.versionsChanged }
            try validatePublicNote(target)
        }
        _ = try savePersonalNote(noteID: note, revisionID: revision, baseID: target?.id, title: title, source: body,
                                 resolving: target.map { Set([$0.id]) }, confirmedResult: true)
    }

    private func saveLongReport(note: UUID, revision: UUID, title: String, body: Data) throws {
        guard String(data: body, encoding: .utf8) != nil else { throw ReaderFailure.invalidCloudData }
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let report = ReaderNoteAttachment(id: revision, noteID: note, filename: "research.md",
            file: .init(fingerprint: digest, bytes: Int64(body.count)), isImage: false,
            name: "研究报告全文.md", revision: try .advancing())
        guard report.isValid else { throw ReaderNoteAttachmentError.invalidFile }
        let excerpt = String(decoding: body.prefix(4096), as: UTF8.self).split(separator: "\n")
            .prefix(12).map { "    " + $0 }.joined(separator: "\n")
        let summary = Data("## 研究报告节选\n\n\(excerpt)\n\n全文 \(body.count) 字节 · SHA-256 \(digest)\n\n\(report.markdown)\n".utf8)
        let db = try store()
        var created: URL?
        do {
            try db.transaction {
                guard try db.notePhase(note) == .active else { throw ReaderNoteError.unavailable }
                if let saved = try db.read(.noteRevision, id: revision.uuidString, as: ReaderNoteRevision.self) {
                    guard saved.noteID == note, saved.title == title, saved.source == summary,
                          let prior = try noteAttachment(revision), prior.sameFile(as: report) else {
                        throw ReaderFailure.invalidCloudData
                    }
                    _ = try file(for: prior)
                    return
                }
                guard try noteAttachment(revision) == nil else { throw ReaderFailure.invalidCloudData }
                let destination = try noteAttachmentURL(id: revision, filename: report.filename)
                // Reuse a verified file left by an interruption before SQLite committed.
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try body.write(to: destination, options: .atomic)
                    created = destination
                }
                try Self.verifyNoteAttachment(report, at: destination)
                let saved = try ReaderNoteRevision(id: revision, noteID: note, parents: [], title: title, source: summary)
                try db.save(report, kind: .noteAttachment, id: revision.uuidString)
                try saveNoteRevision(saved, in: db)
                try db.registerResult(revision)
            }
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            throw error
        }
    }

    func activeCloudPartition() -> String? { partition }

    func currentLibrary() throws -> ReaderLibrary {
        if let scopedLibrary { return scopedLibrary }
        let library = ReaderLibrary(root: try root())
        scopedLibrary = library
        return library
    }

    func acquireReadingLease(for scope: ReaderBookGeneration) throws -> ReaderReadingLease {
        let libraryRoot = try root().standardizedFileURL
        let access: ReaderImportSource? = if let directSource { directSource }
            else if let key = try store().bookFolderPath(for: scope) {
                try? linkedBookFolder(ReaderBookFolder.Reference(key: key).location)?.access
            }
            else { nil as ReaderImportSource? }
        let lease = ReaderReadingLease(root: libraryRoot, scope: scope, library: ReaderLibrary(root: libraryRoot),
                                       folderAccess: access)
        guard try canDownload(scope) else { throw ReaderFailure.missingBook }
        return lease
    }

    func bookDownloadCheckpoint(for scope: ReaderBookGeneration) throws
        -> (directory: URL, lease: ReaderReadingLease) {
        try Task.checkCancellation()
        guard scope.isValid else { throw ReaderFailure.invalidCloudData }
        let libraryRoot = try root().standardizedFileURL
        let lease = ReaderReadingLease(root: libraryRoot, scope: scope, library: ReaderLibrary(root: libraryRoot))
        guard try !store().isClosed(scope) else { throw ReaderFailure.cloudBookGenerationClosed }
        return (ReaderCloudDownloadCache.bookDirectory(in: libraryRoot, scope: scope), lease)
    }

    func indexedSearchUnits(for document: ReaderSearchDocument) throws -> Set<Int> {
        try Task.checkCancellation()
        try validateIndexedSource(document)
        return try store().indexedSearchUnits(for: document)
    }

    func indexSearchUnit(_ unit: Int, passages: [String], in document: ReaderSearchDocument) throws {
        try indexSearchUnit(unit, mappedPassages: passages.map { ReaderSearchPassage(text: $0) }, in: document)
    }

    func indexSearchUnit(_ unit: Int, mappedPassages: [ReaderSearchPassage], in document: ReaderSearchDocument) throws {
        try Task.checkCancellation()
        try validateIndexedSource(document)
        try store().indexSearchUnit(unit, passages: mappedPassages, in: document)
    }

    func clearSearchIndex(for document: ReaderSearchDocument) throws {
        try Task.checkCancellation()
        try store().clearSearchIndex(for: document)
    }

    func pdfSearchPages(_ query: String, in document: ReaderSearchDocument,
                        options: ReaderSearchOptions) throws -> ReaderPDFMatchSummary<Int, ReaderSearchHit> {
        try Task.checkCancellation()
        try validateIndexedSource(document)
        return try store().pdfSearchPages(query, in: document, options: options)
    }

    func searchIndexedText(_ query: String, in document: ReaderSearchDocument,
                           unit: Int?, limit: Int, firstInPassage: Bool = false,
                           options: ReaderSearchOptions = .init()) throws -> [ReaderSearchHit] {
        try Task.checkCancellation()
        try validateIndexedSource(document)
        return try store().searchIndexedText(query, in: document, unit: unit, limit: limit, firstInPassage: firstInPassage, options: options)
    }

    func webAppearance(for bookID: String) throws -> ReaderWebAppearance {
        try store().webAppearance(for: bookID)
    }

    func webAppearanceDirectory() throws -> URL {
        try root().standardizedFileURL
    }

    func saveWebAppearance(_ appearance: ReaderWebAppearance, for bookID: String,
                           expectedGeneration: Int = 0) throws {
        try Task.checkCancellation()
        guard ReaderWebAppearance.textSizes.contains(appearance.textSize) else {
            throw ReaderFailure.storage(String(appLocalized: "Text size is outside the supported range."))
        }
        let database = try store()
        try database.transaction {
            guard try canDownload(.init(bookID: bookID, number: expectedGeneration))
            else { throw ReaderFailure.missingBook }
            try database.saveWebAppearance(appearance, for: bookID)
        }
    }

    private func migrateLocalLibrary(from base: URL, into target: URL) throws {
        let name = "Library.sqlite"
        let existing = base.appending(path: name)
        if FileManager.default.fileExists(atPath: existing.path) {
            if partition == nil {
                try store().checkpointLocalWrites()
                database = nil
            } else {
                try ReaderDatabase(url: existing).checkpointLocalWrites()
            }
        }
        let scratch = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).migration")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        for component in [name, "Books", "PDF Revisions", ReaderDerivedEPUB.directory, ReaderPendingPDFEdit.directory] {
            let source = base.appending(path: component)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: scratch.appending(path: component))
            }
        }
        try FileManager.default.moveItem(at: scratch, to: target)
    }

    func shelfPatch(for changes: Set<ReaderShelfChange>) throws -> ReaderShelfPatch? {
        let database = try store()
        var patch = ReaderShelfPatch()
        for change in changes {
            if case .bookmarks(let ids) = change.field {
                for id in ids where patch.bookmarkIDs.insert(id).inserted {
                    guard let item = try database.read(.bookmark, id: id, as: ReaderBookmark.self) else { continue }
                    guard item.bookID == change.scope.bookID,
                          (item.libraryGeneration ?? 0) == change.scope.number else { return nil }
                    patch.bookmarks[id] = item
                }
            } else {
                guard let book = try database.read(.book, id: change.scope.bookID, as: ReaderBook.self),
                      book.generation == change.scope else { return nil }
                patch.metadata[change] = book
            }
        }
        return patch
    }

    func snapshot() throws -> ReaderLibrarySnapshot {
        let database = try store()
        let catalog = try database.read(.book, as: ReaderBook.self)
        let knownBooks = Set(catalog.map(\.id))
        let books = catalog.filter { book in
            book.supersededByPDFOriginal.map { !knownBooks.contains($0) } ?? true
        }
        let uploaded = try database.uploadedReadingFiles()
        let cloudBooks = Set(books.lazy.filter { book in
            book.originalFileUploaded != false && uploaded.books.contains(book.id)
                && (book.pdfRevisionID.map(uploaded.revisions.contains) ?? true)
                && (book.epubRevisionID.map(uploaded.revisions.contains) ?? true)
        }.map(\.id))
        let root = try root()
        let originals = root.appending(path: "Books", directoryHint: .isDirectory)
        let generations = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0.generation.number) })
        let collections = try database.read(.collection, as: ReaderCollection.self)
        let collectionIDs = Set(collections.map(\.id))
        let revisionsByFile = Dictionary(grouping: try database.readingFileRevisions()) {
            Self.localRevisionURL($0, in: root)
        }
        var booksWithRemovableFiles = Set<String>()
        var localRevisions: [ReaderBookGeneration: Set<String>] = [:]
        for (url, revisions) in revisionsByFile where FileManager.default.isReadableFile(atPath: url.path) {
            let scopes = Set(revisions.map(\.scope))
            if scopes.count == 1, let scope = scopes.first, generations[scope.bookID] == scope.number {
                booksWithRemovableFiles.insert(scope.bookID)
            }
            for revision in revisions where generations[revision.scope.bookID] == revision.scope.number {
                localRevisions[revision.scope, default: []].insert(revision.id)
            }
        }
        let downloadRoot = root.appending(path: ReaderCloudDownloadCache.directoryName, directoryHint: .isDirectory)
        let cachedScopes = Set((try? FileManager.default.contentsOfDirectory(atPath: downloadRoot.path)) ?? [])
        for book in books where cachedScopes.contains(book.generation.originalFilenameStem) {
            let directory = ReaderCloudDownloadCache.bookDirectory(in: root, scope: book.generation)
            if let contents = try? FileManager.default.contentsOfDirectory(atPath: directory.path), !contents.isEmpty {
                booksWithRemovableFiles.insert(book.id)
            }
        }
        var localOriginals = Set<String>()
        var localBooks = Set<String>()
        for book in books where FileManager.default.isReadableFile(atPath: Self.fileURL(book, in: originals).path) {
            localOriginals.insert(book.id)
            let downloaded = localRevisions[book.generation] ?? []
            guard (book.pdfRevisionID.map(downloaded.contains) ?? true),
                  (book.epubRevisionID.map(downloaded.contains) ?? true) else { continue }
            localBooks.insert(book.id)
        }
        let linkedGenerations = try database.bookFolderGenerations()
        let linkedOriginals = Set(books.lazy.filter { linkedGenerations.contains($0.generation) }.map(\.id))
        return try ReaderLibrarySnapshot(
            books: books,
            collections: collections,
            entries: database.read(.membership, as: ReaderCollectionEntry.self).filter {
                collectionIDs.contains($0.collectionID) && generations[$0.bookID] == ($0.libraryGeneration ?? 0)
            },
            bookmarks: database.read(.bookmark, as: ReaderBookmark.self).filter {
                generations[$0.bookID] == ($0.libraryGeneration ?? 0)
            },
            localBooks: localBooks,
            localOriginals: localOriginals,
            linkedOriginals: linkedOriginals,
            booksWithRemovableFiles: booksWithRemovableFiles.union(localOriginals),
            cloudBooks: cloudBooks,
            hasRecoveredNotes: database.hasRecoveredMarks())
    }

    #if os(macOS)
    func positionBook(_ scope: ReaderBookGeneration) throws -> ReaderBook? {
        guard let book = try store().read(.book, id: scope.bookID, as: ReaderBook.self),
              book.generation == scope, book.removedAt == nil else { return nil }
        return book
    }
    #endif

    func readingState(for bookID: String) throws -> (book: ReaderBook, bookmarks: [ReaderBookmark])? {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self), book.removedAt == nil
        else { return nil }
        let bookmarks = try database.read(.bookmark, as: ReaderBookmark.self).filter {
            $0.bookID == bookID && ($0.libraryGeneration ?? 0) == book.generation.number
        }
        return (book, bookmarks)
    }

    struct ReadingPreview: Sendable {
        let book: ReaderBook
        let bookmarks: [ReaderBookmark]
        let marks: [ReaderTextMark]
    }

    func readingPreview(for bookID: String) throws -> ReadingPreview? {
        guard let state = try readingState(for: bookID), state.book.format != .pdf else { return nil }
        let marks = try textMarks(for: state.book.generation, database: store())
        return ReadingPreview(book: state.book, bookmarks: state.bookmarks, marks: marks)
    }

    func saveMissingEPUBCover(_ preview: Data, for scope: ReaderBookGeneration) throws -> Bool {
        try Task.checkCancellation()
        guard ReaderPublicationMetadata.isDisplayableCover(preview) else { return false }
        let database = try store()
        return try database.transaction {
            guard var book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, book.removedAt == nil, book.format == .epub, book.coverPreview == nil
            else { return false }
            book.coverPreview = preview
            try database.save(book, kind: .book, id: book.id)
            return true
        }
    }

    struct PreparedReading: Sendable {
        let book: ReaderBook
        let bookmarks: [ReaderBookmark]
        let file: URL
        let edition: ReaderDerivedEPUB?
        let lease: ReaderReadingLease
    }

    func prepareReading(_ bookID: String,
                        resolveFile: @Sendable (ReaderBook, ReaderDerivedEPUB?) async throws -> URL,
                        validatePublication: @Sendable (URL, ReaderFormat) async throws -> Void,
                        beforeOpening: @Sendable () async -> Void = {}) async throws -> PreparedReading {
        let partition = partitionRevision
        func checkPreparation() throws {
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        }
        func activeBook() throws -> ReaderBook {
            try checkPreparation()
            guard let book = try store().read(.book, id: bookID, as: ReaderBook.self), book.removedAt == nil
            else { throw ReaderFailure.missingBook }
            return book
        }
        func sameEdition(_ requested: ReaderBook, _ current: ReaderBook) -> Bool {
            requested.generation == current.generation && requested.epubRevisionID == current.epubRevisionID
        }

        while true {
            let target = try activeBook()
            let lease = try acquireReadingLease(for: target.generation)
            let edition: ReaderDerivedEPUB?
            if let id = target.epubRevisionID {
                guard let selected = try derivedEPUB(id, for: target.generation) else { throw ReaderFailure.cloudFileNotReady }
                edition = selected
            } else {
                edition = nil
            }
            let download: Result<URL, Error>
            do { download = .success(try await resolveFile(target, edition)) }
            catch { download = .failure(error) }
            // A failed download for an obsolete edition must not hide the newly selected edition.
            guard try sameEdition(target, activeBook()) else { continue }
            let file = try download.get()
            let validation: Result<Void, Error>
            do {
                try await validatePublication(file, edition == nil ? target.format : .epub)
                validation = .success(())
            } catch { validation = .failure(error) }
            // Validation may finish after a switch, including when the old file is unsupported.
            guard try sameEdition(target, activeBook()) else { continue }
            try validation.get()
            await beforeOpening()
            try checkPreparation()
            // Parsing the publication and flushing the previous view both suspend. Read the latest
            // position and bookmarks after those calls, even when the downloaded file is unchanged.
            guard let state = try readingState(for: bookID) else { throw ReaderFailure.missingBook }
            guard sameEdition(target, state.book) else { continue }
            return PreparedReading(book: state.book, bookmarks: state.bookmarks, file: file,
                                   edition: edition, lease: lease)
        }
    }

    struct DirectHistory: Identifiable, Sendable {
        let directory: URL
        let book: ReaderBook
        let partition: UUID
        var id: String { directory.lastPathComponent + book.generation.key }
    }

    struct DirectMerge: Sendable {
        let preview: ReaderBackupPreview
        let source: ReaderImportSource
        let operation: String
        let existingBook: Bool
        let destination: ReaderBookFolder.Location?
        let inPlace: String?
        let completed: Bool
    }

    func directHistories(storage: URL? = nil) throws -> [DirectHistory] {
        let base = try Self.directStorage(storage)
        guard FileManager.default.fileExists(atPath: base.path) else { return [] }
        var result = [DirectHistory]()
        for directory in try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
            try Task.checkCancellation()
            let file = directory.appending(path: "Library.sqlite")
            guard ReaderCloudMerge.isFingerprint(directory.lastPathComponent),
                  try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
                  FileManager.default.fileExists(atPath: file.path) else { continue }
            try ReaderBookFolder.validateFile(file)
            let db = try ReaderDatabase(url: file)
            for book in try db.read(.book, as: ReaderBook.self) {
                result.append(.init(directory: directory, book: book, partition: partitionRevision))
            }
        }
        return result.sorted { ($0.book.title, $0.id) < ($1.book.title, $1.id) }
    }

    func previewDirectMerge(_ history: DirectHistory, source: ReaderImportSource) async throws -> DirectMerge {
        guard history.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let old = ReaderLibrary(root: history.directory)
        let snapshot = try await old.freezeBackup(directScope: history.book.generation)
        let identity = ReaderFileIdentity(history.book)
        guard snapshot.catalog.books.count == 1, snapshot.catalog.books.first.map({ ReaderFileIdentity($0) }) == identity
        else { throw ReaderBackupError.libraryChanged }
        let target = snapshot.workspace.file(identity)
        try await source.coordinatedRead { url, check in
            if snapshot.localFiles.contains(identity.fingerprint) {
                try Self.verifyBookFile(url, identity)
            } else {
                guard try Self.copyAndHash(source: url, destination: target, checkCancellation: check)
                        == (identity.fingerprint, identity.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
            }
        }
        guard history.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        for file in snapshot.catalog.files {
            try Task.checkCancellation()
            try Self.verifyBookFile(snapshot.workspace.file(file), file)
        }
        let preview = try previewRestore(.init(catalog: snapshot.catalog, workspace: snapshot.workspace))
        let scope = preview.restoredCatalog.books[0].generation
        let existing = preview.existing[.init(kind: .book, id: scope.bookID)] != nil
        let location = existing ? nil : try containingLocation(source.url, in: preview.destinations)
        let path = try location?.url.flatMap { try ReaderBookFolder.relativePath(of: source.url, in: $0, siblingInbox: location?.siblingInbox) }
        let destination = location ?? preview.destinations.first { $0.id.isEmpty }
        guard existing || destination?.url != nil else { throw ReaderFailure.storage("首次入库请先设置可写书籍目录。") }
        guard preview.destinations.isEmpty || destination?.url != nil else { throw ReaderBookFolder.Failure.unavailable }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let records = snapshot.catalog.records.sorted { ($0.kind.rawValue, $0.id) < ($1.kind.rawValue, $1.id) }
        let digest = SHA256.hash(data: try encoder.encode(records)).map { String(format: "%02x", $0) }.joined()
        let operation = history.id + ":" + scope.key + ":" + digest
        return DirectMerge(preview: preview, source: source, operation: operation, existingBook: existing,
                           destination: destination, inPlace: path, completed: try store().mergedDirectHistory(operation))
    }

    func mergeDirectHistory(_ merge: DirectMerge) async throws {
        guard merge.preview.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        if try store().mergedDirectHistory(merge.operation) { return }
        guard merge.existingBook || merge.destination?.url != nil else { throw ReaderBookFolder.Failure.unavailable }
        let identity = ReaderFileIdentity(merge.preview.restoredCatalog.books[0])
        try await merge.source.coordinatedRead { url, _ in try Self.verifyBookFile(url, identity) }
        guard merge.preview.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        if try store().mergedDirectHistory(merge.operation) { return }
        guard try importLocations() == merge.preview.destinations else { throw ReaderBackupError.libraryChanged }
        try applyRestore(merge.preview, replaceConflicts: false, destination: merge.destination, direct: merge)
    }

    func freezeBackup(directScope: ReaderBookGeneration? = nil) throws -> ReaderBackupSnapshot {
        let workspace = try ReaderBackupWorkspace()
        let libraryRoot = try root()
        let database = try store()
        return try database.transaction {
            let catalog = try ReaderBackupCatalog(records: database.backupCatalogRecords().filter { record in
                guard let directScope else { return true }
                switch record.kind {
                case .book, .pdfRevision, .epubRevision, .bookmark, .pdfMark, .textMark:
                    return try record.scope() == directScope
                default: return false
                }
            })
            var localFiles = Set<String>()
            for (identity, source) in try backupFiles(catalog, root: libraryRoot) {
                try Task.checkCancellation()
                guard !localFiles.contains(identity.fingerprint) else { continue }
                do {
                    let destination = workspace.file(identity)
                    do { try FileManager.default.linkItem(at: source, to: destination) }
                    catch {
                        do { try FileManager.default.copyItem(at: source, to: destination) }
                        catch {
                            try? FileManager.default.removeItem(at: destination)
                            throw error
                        }
                    }
                    localFiles.insert(identity.fingerprint)
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    continue
                }
            }
            return ReaderBackupSnapshot(catalog: catalog, workspace: workspace,
                                        localFiles: localFiles, libraryRoot: libraryRoot)
        }
    }

    func backupIsForCurrentLibrary(_ backup: ReaderBackupSnapshot) throws -> Bool {
        try root() == backup.libraryRoot
    }

    func previewRestore(_ contents: ReaderBackupContents) throws -> ReaderBackupPreview {
        var encryptedPDFs = Set<String>()
        for book in contents.catalog.books {
            try Task.checkCancellation()
            let file = contents.workspace.file(ReaderFileIdentity(book))
            guard try Self.detectFormat(file, size: book.bytes) == book.format
            else { throw ReaderBackupError.invalidArchive }
            if book.format == .pdf {
                guard let document = PDFCatalogSource(url: file)
                else { throw ReaderBackupError.invalidArchive }
                if document.isEncrypted || document.isLocked { encryptedPDFs.insert(book.id) }
            }
        }
        for edition in contents.catalog.editions {
            try Task.checkCancellation()
            guard try Self.detectFormat(contents.workspace.file(edition.file), size: edition.file.bytes) == .epub
            else { throw ReaderBackupError.invalidArchive }
        }
        for revision in contents.catalog.revisions {
            try Task.checkCancellation()
            guard try Self.matchesRevisionPDF(contents.workspace.file(revision.file), revision: revision)
            else { throw ReaderBackupError.invalidArchive }
        }
        let database = try store()
        let libraryRoot = try root()
        let destinations = try importLocations()
        let catalog: ReaderBackupCatalog
        if encryptedPDFs.isEmpty {
            catalog = contents.catalog
        } else {
            catalog = try ReaderBackupCatalog(records: contents.catalog.records.compactMap { record in
                if record.kind.isAIHistory, let scope = try record.scope(), encryptedPDFs.contains(scope.bookID) {
                    return nil
                }
                guard record.kind == .book, encryptedPDFs.contains(record.id) else { return record }
                var book = try JSONDecoder().decode(ReaderBook.self, from: record.payload)
                book.recordPDFEncryption()
                return .init(kind: .book, id: record.id, payload: try JSONEncoder().encode(book))
            })
        }
        return try database.transaction {
            let generations = try backupDestinationGenerations(contents.catalog, in: database)
            let restored = try catalog.restoring(generations: generations)
            var existing: [ReaderBackupRecord.Key: Data] = [:]
            var conflicts: [ReaderBackupRecord] = []
            for record in restored.records {
                guard let current = try database.currentPayload(of: record) else { continue }
                existing[record.key] = current
                if !ReaderCloudMerge.equivalent(current, record.payload) { conflicts.append(record) }
            }
            return ReaderBackupPreview(contents: contents, libraryRoot: libraryRoot,
                                       partition: partitionRevision, destinations: destinations,
                                       bindings: try restoreBindings(restored, database: database),
                                       destinationGenerations: generations, restoredCatalog: restored,
                                       existing: existing, conflicts: conflicts)
        }
    }

    private func restoreBindings(_ catalog: ReaderBackupCatalog, database: ReaderDatabase) throws
        -> [ReaderBackupRecord.Key: String] {
        var result = [ReaderBackupRecord.Key: String]()
        for book in catalog.books {
            guard try database.migration(book.generation)?.completed != false else {
                throw ReaderFailure.storage("请先完成书库中断的迁移，再恢复备份。")
            }
            result[.init(kind: .book, id: book.id)] = try database.bookFolderPath(for: book.generation)
        }
        for record in catalog.records where record.kind.isFileRevision {
            guard let scope = try record.scope() else { throw ReaderBackupError.invalidArchive }
            result[record.key] = try revisionReference(record.id, scope: scope)?.key
        }
        return result
    }

    private struct RestoredFile {
        let scope: ReaderBookGeneration
        let revision: String?
        let reference: ReaderBookFolder.Reference
        let url: URL
        let stamp: VerifiedFile
        let identity: ReaderFileIdentity
    }

    private func checkRestore(_ preview: ReaderBackupPreview, database: ReaderDatabase,
                              destination: ReaderBookFolder.Location?) throws {
        try Task.checkCancellation()
        guard partitionRevision == preview.partition, try root() == preview.libraryRoot else {
            throw ReaderFailure.cloudAccountChanged
        }
        if let destination {
            guard destination.writable, destination.url != nil, preview.destinations.contains(destination),
                  try importLocations().contains(destination) else { throw ReaderBackupError.libraryChanged }
        }
        guard try backupDestinationGenerations(preview.contents.catalog, in: database) == preview.destinationGenerations,
              try restoreBindings(preview.restoredCatalog, database: database) == preview.bindings else {
            throw ReaderBackupError.libraryChanged
        }
        for record in preview.restoredCatalog.records {
            let current = try database.currentPayload(of: record)
            guard ReaderCloudMerge.equivalent(current, preview.existing[record.key]) else { throw ReaderBackupError.libraryChanged }
            if let current, record.kind.isFileRevision {
                // Never bind bytes to an existing immutable ID with a different page map or owner.
                let decoder = JSONDecoder()
                if record.kind == .pdfRevision {
                    let old = try decoder.decode(ReaderPDFRevision.self, from: current)
                    let next = try decoder.decode(ReaderPDFRevision.self, from: record.payload)
                    guard old.bookID == next.bookID, old.file == next.file, old.pages == next.pages,
                          (old.libraryGeneration ?? 0) == (next.libraryGeneration ?? 0)
                    else { throw ReaderBackupError.invalidArchive }
                } else {
                    let old = try decoder.decode(ReaderDerivedEPUB.self, from: current)
                    let next = try decoder.decode(ReaderDerivedEPUB.self, from: record.payload)
                    guard old.generation == next.generation, old.file == next.file else { throw ReaderBackupError.invalidArchive }
                }
            }
        }
    }

    private func publishRestore(_ preview: ReaderBackupPreview, to location: ReaderBookFolder.Location,
                                direct: DirectMerge?) throws -> [RestoredFile] {
        guard let folder = try linkedBookFolder(location.id), folder.bookmark == location.bookmark,
              folder.access.url == location.url else { throw ReaderBookFolder.Failure.unavailable }
        let catalog = preview.restoredCatalog
        let root = folder.access.url
        if direct?.existingBook != true && direct?.inPlace == nil {
            try ReaderBookFolder.withInbox(in: root, useInbox: location.id.isEmpty, siblingInbox: folder.siblingInbox) { _ in }
        }
        if !catalog.revisions.isEmpty || !catalog.editions.isEmpty {
            try ReaderBookFolder.withInbox(in: root, useInbox: false, revisions: true) { _ in }
        }
        let owners = try store().bookFolderOwners()
        var result = [RestoredFile]()
        func publish(_ identity: ReaderFileIdentity, format: ReaderFormat, scope: ReaderBookGeneration,
                     revision: String? = nil, title: String? = nil) throws {
            try Task.checkCancellation()
            guard try store().bookFolderBookmark(location.id) == location.bookmark else { throw ReaderBackupError.libraryChanged }
            let stem = title?.components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:")))
                .joined(separator: "-") ?? identity.fingerprint
            let path = try publishInbox(preview.contents.workspace.file(identity), in: root,
                useInbox: revision == nil && location.id.isEmpty, revisions: revision != nil, siblingInbox: folder.siblingInbox,
                name: stem + "." + format.rawValue, format: format, fingerprint: identity.fingerprint,
                size: identity.bytes, operation: ReaderBackupCatalog.restoreOperation(identity.fingerprint,
                    kind: revision == nil ? .book : (format == .pdf ? .pdfRevision : .epubRevision), into: scope),
                accepts: { path in
                    guard let owner = owners[ReaderBookFolder.Reference(location.id, path).key] else { return true }
                    return revision == nil && owner == scope
                }) { _ in }
            let url = try folder.file(path)
            let stamp = try VerifiedFile(url, identity)
            try Self.verifyBookFile(url, identity)
            result.append(.init(scope: scope, revision: revision, reference: .init(location.id, path), url: url, stamp: stamp, identity: identity))
        }
        for pdf in catalog.revisions {
            if direct != nil && preview.existing[.init(kind: .pdfRevision, id: pdf.id)] != nil { continue }
            try publish(pdf.file, format: .pdf, scope: .init(bookID: pdf.bookID, number: pdf.libraryGeneration ?? 0), revision: pdf.id)
        }
        for epub in catalog.editions {
            if direct != nil && preview.existing[.init(kind: .epubRevision, id: epub.id)] != nil { continue }
            try publish(epub.file, format: .epub, scope: epub.generation, revision: epub.id)
        }
        for book in catalog.books {
            if direct?.existingBook == true { continue }
            if let direct, let path = direct.inPlace {
                let ref = ReaderBookFolder.Reference(location.id, path)
                let url = try folder.file(path)
                guard owners[ref.key] == nil, url.standardizedFileURL == direct.source.url.standardizedFileURL
                else { throw ReaderBackupError.libraryChanged }
                let identity = ReaderFileIdentity(book)
                let stamp = try VerifiedFile(url, identity)
                try Self.verifyBookFile(url, identity)
                result.append(.init(scope: book.generation, revision: nil, reference: ref, url: url,
                                    stamp: stamp, identity: identity))
                continue
            }
            try publish(ReaderFileIdentity(book), format: book.format, scope: book.generation, title: book.title)
        }
        return result
    }

    func restoreBackup(_ preview: ReaderBackupPreview, replaceConflicts: Bool,
                       destination: ReaderBookFolder.Location? = nil) throws {
        try applyRestore(preview, replaceConflicts: replaceConflicts, destination: destination, direct: nil)
    }

    private func applyRestore(_ preview: ReaderBackupPreview, replaceConflicts: Bool,
                              destination: ReaderBookFolder.Location?, direct: DirectMerge?) throws {
        guard try root() == preview.libraryRoot, preview.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let database = try store()
        let contents = preview.contents
        let restored = preview.restoredCatalog
        if destination == nil && !restored.books.isEmpty && !preview.destinations.isEmpty {
            throw ReaderBookFolder.Failure.unavailable
        }
        try checkRestore(preview, database: database, destination: destination)
        // Check the entire extracted workspace before publishing even the first file.
        for identity in restored.files {
            try Task.checkCancellation()
            try Self.verifyBookFile(contents.workspace.file(identity), identity)
        }
        let published = try destination.map { try publishRestore(preview, to: $0, direct: direct) } ?? []
        var installed: [URL] = []
        do {
            try database.transaction {
                try checkRestore(preview, database: database, destination: destination)
                let manager = FileManager.default
                for record in restored.records {
                    try Task.checkCancellation()
                    let current = preview.existing[record.key]
                    if ReaderCloudMerge.equivalent(current, record.payload) { continue }
                    // A later snapshot of the same direct session must not resurrect a
                    // bookmark or highlight already removed in the destination.
                    if direct != nil, current == nil, record.kind == .bookmark || record.kind == .textMark,
                       try database.hasRecordHistory(record.kind, id: record.id) { continue }
                    if record.kind == .pdfMark {
                        try database.restorePDFAnnotation(record, current: current, replacing: replaceConflicts)
                        continue
                    }
                    // Revision IDs identify immutable files and page maps.
                    let replace = current == nil || (replaceConflicts && !record.kind.isFileRevision && record.kind != .noteRevision
                        && !record.kind.isAIHistory)
                    var selected = replace ? record.payload : current
                    if record.kind == .book {
                        if direct != nil, let current {
                            selected = try ReaderCloudMerge.mergingDirectReading(record.payload, into: current)
                        } else {
                            selected = try ReaderCloudMerge.keepingBookDetails(
                                in: selected, from: replace ? current : record.payload)
                            if replace { selected = try ReaderCloudMerge.restoringReadingStatus(in: selected, over: current) }
                        }
                    } else if record.kind.isFileRevision {
                        selected = try ReaderCloudMerge.keepingRevisionDetails(in: selected, from: record.payload,
                                                                                       kind: record.kind)
                    } else if record.kind == .membership {
                        selected = try ReaderCloudMerge.keepingCollectionOrderKey(in: selected, from: replace ? current : record.payload)
                    } else if record.kind.isNoteOrganization {
                        selected = try ReaderCloudMerge.noteOrganizationPayload(record.kind, local: current, remote: selected)
                    }
                    if destination != nil, current == nil, let payload = selected,
                       record.kind == .book || record.kind.isFileRevision {
                        guard var fields = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
                            throw ReaderBackupError.invalidArchive
                        }
                        if record.kind == .book { fields["originalFileUploaded"] = false }
                        else { fields["folderBacked"] = true }
                        selected = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
                    }
                    if let selected, !ReaderCloudMerge.equivalent(current, selected) {
                        try database.savePayload(selected, kind: record.kind, id: record.id)
                    }
                }
                if restored.records.contains(where: { $0.kind == .noteRevision }) { try database.reconcileNoteAppends() }
                try database.reconcileRetiredNoteRevisions()
                for (identity, target) in try backupFiles(restored, root: preview.libraryRoot, attachmentsOnly: destination != nil,
                                                          skipOriginals: direct?.existingBook == true) {
                    try Task.checkCancellation()
                    if manager.fileExists(atPath: target.path) {
                        let (fingerprint, size) = try Self.hashBookFile(target)
                        guard fingerprint == identity.fingerprint, size == identity.bytes else {
                            throw ReaderBackupError.unavailableFiles([
                                contents.catalog.labels[identity.fingerprint] ?? identity.fingerprint
                            ])
                        }
                        continue
                    }
                    let stage = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).restore")
                    defer { try? manager.removeItem(at: stage) }
                    let source = contents.workspace.file(identity)
                    let (fingerprint, size) = try Self.copyAndHash(source: source, destination: stage)
                    guard fingerprint == identity.fingerprint, size == identity.bytes
                    else { throw ReaderBackupError.invalidArchive }
                    try manager.moveItem(at: stage, to: target)
                    installed.append(target)
                }
                for file in published {
                    try Task.checkCancellation()
                    guard let root = destination?.url,
                          try ReaderBookFolder.file(file.reference.path, in: root, siblingInbox: destination?.siblingInbox) == file.url,
                          try VerifiedFile(file.url, file.identity) == file.stamp else {
                        throw ReaderBackupError.libraryChanged
                    }
                    if let id = file.revision {
                        try database.locateRevision(id, scope: file.scope, reference: file.reference)
                    } else {
                        try database.restoreBookFolderPath(file.reference.key, for: file.scope)
                    }
                }
                if let direct { try database.recordDirectMerge(direct.operation) }
                try Task.checkCancellation()
            }
        } catch {
            for file in installed { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    private func backupDestinationGenerations(_ catalog: ReaderBackupCatalog, in database: ReaderDatabase) throws -> [String: Int] {
        var generations: [String: Int] = [:]
        for book in catalog.books {
            let archived = book.generation.number
            if let current = try database.read(.book, id: book.id, as: ReaderBook.self) {
                if current.generation.number != archived {
                    generations[book.id] = current.generation.number
                }
            } else if let closed = try database.latestClosedGeneration(for: book.id), archived <= closed {
                guard closed < Int(Int32.max) else { throw ReaderFailure.invalidCloudData }
                generations[book.id] = closed + 1
            }
        }
        return generations
    }

    private func backupFiles(_ catalog: ReaderBackupCatalog, root: URL, attachmentsOnly: Bool = false,
                             skipOriginals: Bool = false) throws -> [(ReaderFileIdentity, URL)] {
        let attachments = try catalog.attachments.map { ($0.file, try noteAttachmentURL(id: $0.id, filename: $0.filename)) }
        if attachmentsOnly { return attachments }
        let originals = root.appending(path: "Books", directoryHint: .isDirectory)
        let revisions = try revisionDirectory()
        let editions = try catalog.editions.map { ($0.file, try derivedFile($0.file)) }
        return editions + (skipOriginals ? [] : catalog.books).map { (ReaderFileIdentity($0), Self.fileURL($0, in: originals)) }
            + catalog.revisions.map { ($0.file, revisions.appending(path: "\($0.file.fingerprint).pdf")) } + attachments
    }

    func derivedEPUB(_ id: String, for scope: ReaderBookGeneration) throws -> ReaderDerivedEPUB? {
        guard let edition = try store().read(.epubRevision, id: id, as: ReaderDerivedEPUB.self),
              edition.generation == scope else { return nil }
        return edition
    }

    func derivedEPUBs(for scope: ReaderBookGeneration) throws -> [ReaderDerivedEPUB] {
        try store().read(.epubRevision, as: ReaderDerivedEPUB.self)
            .filter { $0.generation == scope }.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
    }

    func updateRevisionDetails(_ details: ReaderRevisionDetails, editionID: String, kind: ReaderRecordKind,
                               scope: ReaderBookGeneration, expected: ReaderRevisionDetails?) throws {
        let database = try store()
        try database.transaction {
            let book = try offlineBook(scope, partition: partitionRevision)
            let payload: Data
            switch kind {
            case .pdfRevision:
                guard book.format == .pdf, var revision = try pdfRevision(editionID, for: book.id),
                      revision.retired != true, revision.details == expected else { throw ReaderFailure.editionChanged }
                guard revision.details != details else { return }
                revision.details = details
                payload = try JSONEncoder().encode(revision)
            case .epubRevision:
                guard book.format == .azw3, var edition = try derivedEPUB(editionID, for: scope),
                      edition.details == expected else { throw ReaderFailure.editionChanged }
                guard edition.details != details else { return }
                edition.details = details
                payload = try JSONEncoder().encode(edition)
            default: throw ReaderFailure.invalidEdition
            }
            try ReaderCloudMerge.decode(.init(kind: kind, id: editionID, version: "details", payload: payload))
            try database.savePayload(payload, kind: kind, id: editionID)
        }
    }

    private func derivedDirectory() throws -> URL {
        let folder = try root().appending(path: ReaderDerivedEPUB.directory, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func derivedFile(_ identity: ReaderFileIdentity) throws -> URL {
        guard identity.isValid else { throw ReaderFailure.invalidCloudData }
        return try derivedDirectory().appending(path: "\(identity.fingerprint).epub")
    }

    func importDerivedEPUB(from source: URL, converter: String, for original: ReaderBook,
                           expectedFile: ReaderFileIdentity? = nil) async throws -> ReaderDerivedEPUB {
        let scope = original.generation
        let partition = partitionRevision
        let label = converter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.utf8.count <= 256, original.format == .azw3 else { throw ReaderFailure.invalidEdition }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let stage = try derivedDirectory().appending(path: ".\(UUID().uuidString).import")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (hash, bytes) = try Self.copyAndHash(source: source, destination: stage)
        let identity = ReaderFileIdentity(fingerprint: hash, bytes: bytes)
        if let expectedFile, identity != expectedFile { throw ReaderBookFolder.Failure.fileChanged }
        guard try Self.detectFormat(stage, size: bytes) == .epub else { throw ReaderFailure.invalidEdition }
        _ = try await ReaderPublicationValidation.read(file: stage, format: .epub)
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let database = try store()
        let target = try derivedFile(identity)
        var installed = false
        do {
            return try database.transaction {
                if expectedFile != nil, let book = try existingBook(forRegistration: identity) {
                    throw ExistingRegistration(book: book)
                }
                guard var book = try database.read(.book, id: original.id, as: ReaderBook.self),
                      book.format == .azw3, book.generation == scope, book.removedAt == nil,
                      book.preferredEditionID == original.preferredEditionID else { throw ReaderFailure.editionChanged }
                let edition = try derivedEPUBs(for: scope).first { $0.file == identity && $0.converter == label }
                    ?? ReaderDerivedEPUB(id: UUID().uuidString, bookID: book.id, file: identity, converter: label,
                                         createdAt: Date(), libraryGeneration: book.libraryGeneration)
                let exists = FileManager.default.fileExists(atPath: target.path)
                if exists {
                    let (hash, bytes) = try Self.hashBookFile(target)
                    guard hash == identity.fingerprint, bytes == identity.bytes else { throw ReaderFailure.invalidEdition }
                }
                if try derivedEPUB(edition.id, for: scope) == nil {
                    try database.save(edition, kind: .epubRevision, id: edition.id)
                }
                if book.epubRevisionID != edition.id {
                    book.preferredEditionID = edition.id
                    try database.save(book, kind: .book, id: book.id)
                }
                if !exists {
                    try FileManager.default.moveItem(at: stage, to: target)
                    installed = true
                }
                return edition
            }
        } catch {
            if installed {
                try? database.transaction {
                    let editions = try database.read(.epubRevision, as: ReaderDerivedEPUB.self)
                    if !editions.contains(where: { $0.file == identity }) {
                        try FileManager.default.removeItem(at: target)
                    }
                }
            }
            throw error
        }
    }

    func selectEdition(_ id: String?, for original: ReaderBook) throws {
        let database = try store()
        try database.transaction {
            guard var book = try database.read(.book, id: original.id, as: ReaderBook.self), book.format == .azw3,
                  book.generation == original.generation, book.removedAt == nil,
                  book.preferredEditionID == original.preferredEditionID else { throw ReaderFailure.editionChanged }
            if let id, try derivedEPUB(id, for: book.generation) == nil { throw ReaderFailure.invalidEdition }
            guard id != book.epubRevisionID else { return }
            book.preferredEditionID = id ?? book.id
            try database.save(book, kind: .book, id: book.id)
        }
    }

    func file(for edition: ReaderDerivedEPUB) throws -> URL {
        guard try !store().isClosed(edition.generation), try matchesStoredEdition(edition)
        else { throw ReaderFailure.missingBook }
        if let migrated = try migratedRevision(edition.id, file: edition.file, scope: edition.generation) { return migrated }
        let url = try derivedFile(edition.file)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw ReaderFailure.missingBook }
        try verifyForReading(url, edition.file)
        return url
    }

    private func matchesStoredEdition(_ edition: ReaderDerivedEPUB) throws -> Bool {
        guard var current = try derivedEPUB(edition.id, for: edition.generation) else { return false }
        current.details = edition.details
        return current == edition
    }

    func installCloudEdition(_ source: URL, for edition: ReaderDerivedEPUB) throws -> URL {
        try Task.checkCancellation()
        let target = try derivedFile(edition.file)
        let stage = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (hash, bytes) = try Self.copyAndHash(source: source, destination: stage)
        guard hash == edition.file.fingerprint, bytes == edition.file.bytes,
              try Self.detectFormat(stage, size: bytes) == .epub else { throw ReaderFailure.invalidEdition }
        try Task.checkCancellation()
        return try store().transaction {
            guard try canDownload(edition.generation), try matchesStoredEdition(edition)
            else { throw ReaderFailure.missingBook }
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.moveItem(at: stage, to: target)
            }
            return target
        }
    }

    func importBook(from source: URL) async throws -> ReaderBook {
        try await importBook(from: ReaderImportSource(source))
    }

    func importBook(from source: ReaderImportSource) async throws -> ReaderBook {
        var locations = try importLocations()
        if let inbox = try? localBookInboxLocation() { locations.insert(inbox, at: 0) }
        if let inbox = try inboxImportEntry(for: source.url, in: locations) {
            guard let home = try homeBookImportLocation() else { throw ReaderBookFolder.Failure.unavailable }
            do { return try await receiveInboxBook(inbox, to: home) }
            catch let duplicate as ExistingRegistration {
                guard duplicate.book.removedAt == nil else { throw ReaderFailure.missingBook }
                return duplicate.book
            }
        }
        let localOnly = customRoot == nil && defaultsToLocalBook(source.url)
        if !localOnly, customRoot == nil, try importLocations().isEmpty {
            throw ReaderFailure.storage("请先在书库设置中选择可写的本机书籍目录。")
        }
        do { return try await importManagedBook(from: source, localOnly: localOnly) }
        catch { throw ReaderFailure.importFailure(from: error) }
    }

    private func defaultsToLocalBook(_ source: URL) -> Bool {
        #if os(macOS)
        let path = source.resolvingSymlinksInPath().pathComponents
        let roots = [try? storedWorkDirectory(), try? iCloudBookDirectory()].compactMap { $0 }
        return !roots.contains { path.starts(with: $0.resolvingSymlinksInPath().pathComponents) }
        #else
        return false
        #endif
    }

    private func importPlanLocations(useMyFilesInbox: Bool) throws -> [ReaderBookFolder.Location] {
        let linked = try importLocations()
        var locations = linked.filter { !$0.id.isEmpty }
        if let home = try? homeBookImportLocation() { locations.insert(home, at: 0) }
        #if os(macOS)
        let local = ReaderBookFolder.Location(id: ReaderBookFolder.Plan.localOnly, name: String(appLocalized: "仅在此 Mac"),
                                             bookmark: Data(), url: try root().appending(path: "Books"))
        return [local] + locations
        #else
        let inbox = useMyFilesInbox ? try? localBookInboxLocation() : linked.first { $0.id.isEmpty }
        if let inbox { locations.insert(inbox, at: 0) }
        return locations
        #endif
    }

    func importLocations() throws -> [ReaderBookFolder.Location] {
        try bookFolderLocations().filter(\.writable)
    }

    func homeBookImportLocation() throws -> ReaderBookFolder.Location? {
        guard let folder = try linkedBookFolder(ReaderBookFolder.home) else { return nil }
        return .init(id: folder.location, name: String(appLocalized: "主目录"),
                     bookmark: folder.bookmark, url: folder.access.url)
    }

    private func localBookInboxLocation() throws -> ReaderBookFolder.Location? {
        guard let folder = try linkedBookFolder(ReaderBookFolder.localInbox), let inbox = folder.siblingInbox else { return nil }
        // When the old primary bookshelf already used this local Inbox, keep
        // its file keys so existing books and pending moves stay associated.
        if try store().inboxEnabled(), let previous = try linkedBookFolder(""),
           previous.siblingInbox?.resolvingSymlinksInPath() == inbox.resolvingSymlinksInPath() {
            return .init(id: previous.location, name: "Inbox", bookmark: previous.bookmark,
                         url: previous.access.url, siblingInbox: inbox)
        }
        return .init(id: folder.location, name: "Inbox", bookmark: folder.bookmark, url: folder.access.url, siblingInbox: inbox)
    }

    func primaryBookFolderConfiguration() throws -> (configured: Bool, synced: Bool) {
        let database = try store()
        return (try database.bookFolderBookmark() != nil, try database.iCloudBookDirectoryBookmark() != nil)
    }

    func bookFolderLocations() throws -> [ReaderBookFolder.Location] {
        let database = try store()
        var result = try database.categoryLocations()
        if try database.inboxEnabled(), let bookmark = try database.bookFolderBookmark() {
            result.insert(.init(id: "", name: "Inbox", bookmark: bookmark), at: 0)
        }
        return try result.map { value in
            var location = value
            location.url = try? ReaderMarkdownWorkspace.resolve(value.bookmark)
            if value.id.isEmpty, location.url != nil {
                location.siblingInbox = try linkedBookFolder()?.siblingInbox
            }
            return location
        }
    }

    func addBookCategory(_ label: String, folder: URL, writable: Bool = true) throws {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let locations = try bookFolderLocations()
        let access = ReaderImportSource(folder)
        defer { withExtendedLifetime(access) {} }
        guard !name.isEmpty, name.lowercased() != "inbox",
              !locations.contains(where: { location in
                  location.name.caseInsensitiveCompare(name) == .orderedSame ||
                  location.url?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path ||
                  (location.id.isEmpty && location.url.map {
                      ReaderBookFolder.conflictsWithInbox(folder, primary: $0, siblingInbox: location.siblingInbox)
                  } == true)
              })
        else { throw ReaderFailure.storage("请使用不同的分类名和存储目录。") }
        if writable {
            guard try store().inboxEnabled() else { throw ReaderBookFolder.Failure.unavailable }
            try ReaderBookFolder.withInbox(in: folder, useInbox: false) { _ in }
        }
        let bookmark = try ReaderBookFolder.bookmark(for: folder, writable: writable)
        try store().addCategory(name, bookmark: bookmark, writable: writable)
    }

    func syncBookSources(account: String) throws -> [String] {
        guard partition == account, let root = try iCloudBookDirectory() else {
            throw ReaderFailure.cloudAccountChanged
        }
        let key = "readerBookSourceDevice"
        let device = UserDefaults.standard.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
        UserDefaults.standard.set(device.uuidString, forKey: key)
        let paths = try bookFolderLocations().filter(\.isExternalSource).compactMap {
            $0.url.flatMap(ReaderBookFolder.drivePath)
        }
        return try ReaderBookFolder.sharedSources(
            in: root.deletingLastPathComponent().appendingPathComponent("BookSources", isDirectory: true),
            device: device, local: Set(paths))
    }

    func authorizeBookSource(_ folder: URL, renewing sourceID: String? = nil) throws {
        let access = ReaderImportSource(folder)
        defer { withExtendedLifetime(access) {} }
        let database = try store()
        let categories = try database.categoryLocations()
        let canonicalPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let existing = categories.first { category in
            guard let url = try? ReaderMarkdownWorkspace.resolve(category.bookmark) else { return false }
            return url.resolvingSymlinksInPath().standardizedFileURL.path == canonicalPath
        }
        if let sourceID, existing?.id != sourceID {
            throw ReaderFailure.storage(String(appLocalized: "Choose the folder already linked to this book source."))
        }
        if let bookmark = try database.bookFolderBookmark(), let primary = try? ReaderMarkdownWorkspace.resolve(bookmark),
           ReaderBookFolder.conflictsWithInbox(
            folder, primary: primary, siblingInbox: try bookWorkspace().map(Self.siblingInboxURL(in:))
        ) {
            throw ReaderFailure.storage(String(appLocalized: "此目录已用作分类存储位置。"))
        }
        if let existing, !existing.isExternalSource {
            throw ReaderFailure.storage(String(appLocalized: "此目录已用作分类存储位置。"))
        }
        // Connecting only stores the picker grant; providers can check write access when a file is written.
        let bookmark = try ReaderBookFolder.bookmark(for: folder, writable: true)
        if let existing {
            try database.authorizeExternalBookSource(existing, bookmark: bookmark)
            discardFolderPreviews(location: existing.id)
        } else {
            let names = Set(categories.map { $0.name.lowercased() }).union(["inbox"])
            let stem = folder.lastPathComponent
            var name = stem
            var suffix = 2
            while names.contains(name.lowercased()) {
                name = "\(stem) (\(suffix))"
                suffix += 1
            }
            try database.addCategory(name, bookmark: bookmark, writable: true, external: true)
        }
    }

    func removeBookCategory(_ id: UUID) throws {
        try store().removeCategory(id)
        discardFolderPreviews(location: id.uuidString)
    }

    private func containingLocation(_ url: URL, in locations: [ReaderBookFolder.Location]) throws -> ReaderBookFolder.Location? {
        for location in locations.sorted(by: { ($0.url?.pathComponents.count ?? 0) > ($1.url?.pathComponents.count ?? 0) }) {
            guard let root = location.url else { continue }
            if let path = try ReaderBookFolder.relativePath(of: url, in: root, siblingInbox: location.siblingInbox),
               location.id != ReaderBookFolder.localInbox || path.hasPrefix("Inbox/") { return location }
        }
        return nil
    }

    func previewImports(_ sources: [ReaderImportSource]) async throws -> ReaderBookFolder.Plan? {
        let useMyFilesInbox = await Self.usesFixedIPadWorkDirectory
        let partition = partitionRevision
        let locations = try importPlanLocations(useMyFilesInbox: useMyFilesInbox)
        guard !locations.isEmpty else { return nil }
        let database = try store()
        let owners = try database.bookFolderOwners()
        var linkedLocations = try importLocations()
        if let inbox = try? localBookInboxLocation() { linkedLocations.insert(inbox, at: 0) }
        let defaultDestination = locations.first { ReaderBookFolder.isInboxLocation($0.id) } ??
            locations.first { $0.id == ReaderBookFolder.home } ??
            locations.first { $0.id == ReaderBookFolder.Plan.localOnly }
        var items = [ReaderBookFolder.Plan.Item]()
        for source in sources {
            try Task.checkCancellation()
            let inbox = try inboxImportEntry(for: source.url, in: linkedLocations)
            let localOnly = defaultsToLocalBook(source.url)
            let place = localOnly || inbox != nil ? nil : try? containingLocation(source.url, in: linkedLocations)
            var item = ReaderBookFolder.Plan.Item(source: source, inPlace: place, version: .init(source.url))
            if let inbox {
                item.inboxEntry = inbox
                item.defaultCategory = ReaderBookFolder.home
            } else if localOnly {
                item.defaultCategory = ReaderBookFolder.Plan.localOnly
            } else if let defaultDestination {
                item.defaultCategory = defaultDestination.id
            }
            if !owners.isEmpty, !ReaderBookFolder.placeholder(source.url),
               let id = try? await source.coordinatedRead({ url, check in
                   try Self.hashBookFile(url, checkCancellation: check).0
               }), partition == partitionRevision,
               let book = try database.read(.book, id: id, as: ReaderBook.self), book.removedAt == nil,
               let previous = try? linkedOriginal(for: book),
               !ReaderBookFolder.placeholder(previous.source.url),
               let stamp = try? ReaderBookFolder.FileIdentity(previous.source.url),
               (try? Self.hashBookFile(previous.source.url).0) == id {
                item.registeredURL = previous.source.url
                item.existing = .init(relativePath: previous.relativePath, format: book.format,
                    bookmark: previous.bookmark, location: previous.location, registered: true,
                    fingerprint: id, identity: stamp)
            }
            items.append(item)
        }
        try Task.checkCancellation()
        guard partition == partitionRevision, try importPlanLocations(useMyFilesInbox: useMyFilesInbox) == locations else {
            throw ReaderBookFolder.Failure.unavailable
        }
        return .init(partition: partition, locations: locations, items: items)
    }

    private func inboxImportEntry(for source: URL, in locations: [ReaderBookFolder.Location]) throws -> ReaderBookFolder.Entry? {
        guard let format = ReaderFormat(rawValue: source.pathExtension.lowercased()) else { return nil }
        for location in locations where ReaderBookFolder.isInboxLocation(location.id) {
            guard let root = location.url,
                  let path = try ReaderBookFolder.relativePath(of: source, in: root, siblingInbox: location.siblingInbox),
                  path.hasPrefix("Inbox/") else { continue }
            return .init(relativePath: path, format: format, bookmark: location.bookmark, location: location.id)
        }
        return nil
    }

    func confirmImport(_ plan: ReaderBookFolder.Plan, item: ReaderBookFolder.Plan.Item,
                       category: String, moveExisting: Bool = false) async throws -> ReaderBook {
        guard plan.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard let item = plan.items.first(where: { $0.id == item.id }) else { throw ReaderBookFolder.Failure.unavailable }
        if let version = item.version, ReaderBookFolder.Plan.Item.Version(item.source.url) != version {
            throw ReaderBookFolder.Failure.fileChanged
        }
        if let inbox = item.inboxEntry {
            guard let home = plan.locations.first(where: { $0.id == ReaderBookFolder.home }) else {
                throw ReaderBookFolder.Failure.unavailable
            }
            do { return try await receiveInboxBook(inbox, to: home) }
            catch let duplicate as ExistingRegistration {
                guard duplicate.book.removedAt == nil else { throw ReaderFailure.missingBook }
                return duplicate.book
            }
        }
        if let entry = item.existing {
            guard let id = entry.fingerprint,
                  try await item.source.coordinatedRead({ url, check in
                      try Self.hashBookFile(url, checkCancellation: check).0
                  }) == id, plan.partition == partitionRevision,
                  let book = try store().read(.book, id: id, as: ReaderBook.self), book.removedAt == nil,
                  let linked = try linkedOriginal(for: book), linked.bookmark == entry.bookmark,
                  linked.source.url == item.registeredURL, try ReaderBookFolder.FileIdentity(linked.source.url) == entry.identity,
                  try Self.hashBookFile(linked.source.url) == (id, book.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
            if moveExisting {
                guard category != ReaderBookFolder.Plan.localOnly,
                      let target = plan.locations.first(where: { $0.id == category }) else { throw ReaderBookFolder.Failure.unavailable }
                try await moveInboxBook(entry, to: target)
            }
            return book
        }
        guard !moveExisting, let target = item.inPlace ?? plan.locations.first(where: { $0.id == category }),
              target.url != nil else { throw ReaderBookFolder.Failure.unavailable }
        do {
            if target.id == ReaderBookFolder.Plan.localOnly { return try await importManagedBook(from: item.source, localOnly: true) }
            if target.id == ReaderBookFolder.home {
                return try await importManagedBook(from: item.source, approved: target, explicitDestination: true)
            }
            return try await importManagedBook(from: item.source, approved: target, inPlace: item.inPlace != nil,
                                               explicitDestination: item.defaultCategory == ReaderBookFolder.Plan.localOnly)
        }
        catch { throw ReaderFailure.importFailure(from: error) }
    }

    private func importManagedBook(from source: ReaderImportSource, approved: ReaderBookFolder.Location? = nil,
                                   inPlace: Bool = false, localOnly: Bool = false,
                                   explicitDestination: Bool = false) async throws -> ReaderBook {
        let destinationPartition = partitionRevision
        var locations = localOnly ? [] : try importLocations()
        if approved?.id == ReaderBookFolder.localInbox, let inbox = try? localBookInboxLocation() { locations.insert(inbox, at: 0) }
        let existing = try containingLocation(source.url, in: locations)
        if let approved {
            let available = try approved.id == ReaderBookFolder.home ? homeBookImportLocation() == approved : locations.contains(approved)
            guard available, explicitDestination || ((existing != nil) == inPlace && (existing == nil || existing == approved))
            else { throw ReaderBookFolder.Failure.unavailable }
        }
        if let existing, !explicitDestination || existing == approved, let root = existing.url,
           let path = try ReaderBookFolder.relativePath(of: source.url, in: root, siblingInbox: existing.siblingInbox) {
            guard let format = ReaderFormat(rawValue: source.url.pathExtension.lowercased()) else {
                throw ReaderFailure.invalidFormat
            }
            let entry = ReaderBookFolder.Entry(relativePath: path, format: format, bookmark: existing.bookmark, location: existing.id)
            guard let book = try await openBookFolderEntry(entry, expected: nil, automaticHomeRegistration: false,
                                                          promoteLocalBook: approved != nil) else { throw ReaderFailure.missingBook }
            return book
        }
        let folder = approved == nil && locations.isEmpty ? nil : try linkedBookFolder(approved?.id ?? "")
        if (approved != nil || !locations.isEmpty) && (folder == nil || (approved == nil && !locations.contains { $0.id.isEmpty })) {
            throw ReaderBookFolder.Failure.unavailable
        }
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let staging = directory.appending(path: ".\(UUID().uuidString).import")
        defer { try? FileManager.default.removeItem(at: staging) }

        let (fingerprint, size) = try await source.coordinatedRead { url, checkCancellation in
            try Self.copyAndHash(source: url, destination: staging, checkCancellation: checkCancellation)
        }
        guard destinationPartition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        return try await catalogBook(at: staging, filename: source.url.lastPathComponent,
                                     fingerprint: fingerprint, size: size, partition: destinationPartition, inbox: folder,
                                     localOnly: localOnly, promoteLocalBook: approved != nil)
    }

    private struct LinkedOriginal {
        let bookmark: Data
        let relativePath: String
        var location = ""
    }

    private func prepareCatalogBook(at file: URL, filename: String, fingerprint: String, size: Int64,
                                    partition: UUID, external: Bool, requireNew: Bool) async throws -> (ReaderBook, PDFCatalogSource?) {
        try Task.checkCancellation()
        guard partitionRevision == partition else { throw ReaderFailure.cloudAccountChanged }
        let format = try Self.detectFormat(file, size: size)
        let originalPDF: PDFCatalogSource?
        let metadata: ReaderPublicationMetadata?
        if format == .pdf {
            guard let document = PDFCatalogSource(url: file) else {
                throw ReaderFailure.invalidFormat
            }
            originalPDF = document
            metadata = nil
        } else {
            originalPDF = nil
            metadata = try await ReaderPublicationValidation.read(file: file, format: format)
        }
        try Task.checkCancellation()
        guard partitionRevision == partition else { throw ReaderFailure.cloudAccountChanged }
        let database = try store()
        var book: ReaderBook
        if let existing = try database.read(.book, id: fingerprint, as: ReaderBook.self) {
            guard !requireNew else { throw ReaderFailure.storage("这份文件已在书库或最近删除中，请查看已有书目。") }
            book = existing
            book.removedAt = nil
        } else {
            book = ReaderBook(
                id: fingerprint, format: format, bytes: size, addedAt: Date(),
                title: (filename as NSString).deletingPathExtension, author: "")
            if external { book.originalFileUploaded = false }
            if let closed = try database.latestClosedGeneration(for: fingerprint) {
                guard closed < Int(Int32.max) else { throw ReaderFailure.invalidCloudData }
                book.libraryGeneration = closed + 1
            }
            if let document = originalPDF {
                book.requiresPassword = document.isLocked
                book.pdfEncrypted = document.isEncrypted || document.isLocked
                if !document.isLocked {
                    book.applyPublicationMetadata(.init(title: document.title, author: document.author,
                                                        coverPreview: document.cover.flatMap(Self.pdfCover)))
                }
            }
        }
        if let document = originalPDF, document.isEncrypted || document.isLocked {
            book.recordPDFEncryption()
        }
        if let metadata { book.applyPublicationMetadata(metadata) }
        if format == .pdf, book.pdfImportName == nil, ReaderNotebook.validName(filename) {
            book.pdfImportName = filename
        }
        return (book, originalPDF)
    }

    private func catalogBook(at file: URL, filename: String, fingerprint: String, size: Int64,
                             partition: UUID, linked: LinkedOriginal? = nil,
                             inbox: FolderAccess? = nil, replacement: ChangedBookPreview? = nil,
                             transfer: OriginalTransfer? = nil, automaticHomeRegistration: Bool = false,
                             localOnly: Bool = false, promoteLocalBook: Bool = false,
                             uniqueRegistration: Bool = false) async throws -> ReaderBook {
        let prepared = try await prepareCatalogBook(at: file, filename: filename, fingerprint: fingerprint, size: size,
                                                    partition: partition, external: linked != nil || inbox != nil,
                                                    requireNew: replacement != nil)
        guard partitionRevision == partition else { throw ReaderFailure.cloudAccountChanged }
        try Task.checkCancellation()
        if uniqueRegistration, let book = try existingBook(forRegistration: .init(fingerprint: fingerprint, bytes: size)) {
            throw ExistingRegistration(book: book)
        }
        var book = prepared.0
        let originalPDF = prepared.1
        let format = book.format
        let database = try store()
        var linked = linked
        if let replacement { try validateReplacement(replacement) }
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let destination = Self.fileURL(book, in: directory)
        // A pre-existing sandbox original still wins during reading. Do not publish a
        // second, unused copy when the same book is imported after enabling Inbox.
        let promote = try promoteLocalBook && database.isLocalBook(fingerprint)
        let reuseManaged = replacement == nil && !promote && inbox != nil && FileManager.default.fileExists(atPath: destination.path)
        if reuseManaged {
            guard try Self.hashBookFile(destination) == (fingerprint, size) else { throw ReaderBookFolder.Failure.fileChanged }
        } else if let inbox {
            guard try database.bookFolderBookmark(inbox.location) == inbox.bookmark,
                  try ReaderMarkdownWorkspace.resolve(inbox.bookmark) == inbox.access.url,
                  try !inbox.location.isEmpty || database.inboxEnabled() else {
                throw ReaderBookFolder.Failure.unavailable
            }
            if let previous = try? linkedOriginal(for: book),
               (try? ReaderBookFolder.validateFile(previous.source.url)) != nil,
               let match = try? Self.hashBookFile(previous.source.url), match == (fingerprint, size) {
                linked = LinkedOriginal(bookmark: previous.bookmark, relativePath: previous.relativePath,
                                        location: previous.location)
            } else {
                let (id, name) = try database.beginInboxImport(fingerprint, filename: filename)
                let relative = try publishBook(file, to: inbox, name: name, format: format,
                                               fingerprint: fingerprint, size: size, operation: id) { path in
                    let key = ReaderBookFolder.Reference(inbox.location, path).key
                    try database.planInboxTarget(key, fingerprint: fingerprint, operation: id)
                }
                linked = LinkedOriginal(bookmark: inbox.bookmark, relativePath: relative, location: inbox.location)
            }
        }
        if let linked {
            guard let folder = try linkedBookFolder(linked.location), folder.bookmark == linked.bookmark else {
                throw ReaderBookFolder.Failure.unavailable
            }
            let target = try folder.file(linked.relativePath)
            try ReaderBookFolder.validateFile(target)
            guard try Self.hashBookFile(target) == (fingerprint, size) else { throw ReaderBookFolder.Failure.fileChanged }
        }
        try Task.checkCancellation()
        var publishedFile = false
        do {
            try database.transaction {
                if localOnly {
                    if let current = try database.read(.book, id: fingerprint, as: ReaderBook.self) {
                        if try !database.isLocalBook(fingerprint) {
                            guard current.removedAt == nil else { throw ReaderFailure.missingBook }
                            book = current
                            return
                        }
                    } else {
                        try database.keepBookLocal(fingerprint)
                    }
                }
                if promote {
                    try database.beginSyncingLocalBook(book.generation)
                    book.originalFileUploaded = false
                }
                if let linked, try database.bookFolderBookmark(linked.location) != linked.bookmark {
                    throw ReaderBookFolder.Failure.unavailable
                }
                if automaticHomeRegistration {
                    // A scan can resume after the user has removed the book.
                    if let current = try database.read(.book, id: fingerprint, as: ReaderBook.self) {
                        guard current.generation == book.generation, current.removedAt == nil else {
                            throw ReaderFailure.missingBook
                        }
                    } else {
                        guard try database.latestClosedGeneration(for: fingerprint) == nil,
                              try !database.containsReadingRevision(fingerprint: fingerprint) else {
                            throw ReaderFailure.missingBook
                        }
                    }
                }
                if let replacement {
                    try validateReplacement(replacement)
                    guard try database.read(.book, id: fingerprint, as: ReaderBook.self) == nil,
                          try database.latestClosedGeneration(for: fingerprint) == book.libraryGeneration.map({ $0 - 1 })
                    else { throw ReaderBookFolder.Failure.fileChanged }
                }
                if let transfer, let replacement {
                    try applyTransfer(transfer, preview: replacement, to: &book, database: database)
                }
                if let document = originalPDF { try adoptOriginalPDFAnnotations(from: document, in: &book, database: database) }
                try database.save(book, kind: .book, id: book.id)
                if let linked {
                    // A published original is visible before its history has committed.
                    // Registering it here would hide the unfinished migration from retries.
                    if try database.migration(book.generation)?.completed == false {
                        throw ReaderFailure.storage("请先在书库设置中完成这本书的迁移。")
                    }
                    try database.saveBookFolderPath(ReaderBookFolder.Reference(linked.location, linked.relativePath).key,
                                                    for: book.generation, insertOnly: replacement?.revision == true)
                    try database.finishInboxImport(fingerprint)
                } else if directSource == nil, !FileManager.default.fileExists(atPath: destination.path) {
                    try FileManager.default.moveItem(at: file, to: destination)
                    publishedFile = true
                }
            }
        } catch {
            if publishedFile { try? FileManager.default.removeItem(at: destination) }
            throw error
        }
        return book
    }

    func adoptOriginalPDFDrawingAnnotations(for scope: ReaderBookGeneration, source: URL) throws -> ReaderBook? {
        let database = try store()
        guard var book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
              book.generation == scope, book.removedAt == nil, book.format == .pdf,
              book.nativePDFDrawingAnnotationsAdopted != true || book.nativePDFInkGeometryAdopted != true
                || book.nativePDFShapeGeometryAdopted != true,
              let document = PDFCatalogSource(url: source) else { return nil }
        return try database.transaction {
            try adoptOriginalPDFAnnotations(from: document, in: &book, database: database)
            guard book.nativePDFDrawingAnnotationsAdopted == true, book.nativePDFInkGeometryAdopted == true else { return nil }
            try database.save(book, kind: .book, id: book.id)
            return book
        }
    }

    private func adoptOriginalPDFAnnotations(from source: PDFCatalogSource, in book: inout ReaderBook,
                                             database: ReaderDatabase) throws {
        let adoptGeometry = book.nativePDFShapeGeometryAdopted != true
        let adoptDrawings = book.nativePDFDrawingAnnotationsAdopted != true || book.nativePDFInkGeometryAdopted != true
        guard adoptDrawings || adoptGeometry, !source.isEncrypted, !source.isLocked,
              source.pageCount <= ReaderPDFRevision.maximumPages else { return }
        let inspection = try source.inspection()
        guard inspection.allowsEditing else { return }
        if !inspection.hasLibraryAnnotations {
            recordCompletedAnnotationImport(in: &book)
            return
        }
        let inkOnly = book.nativePDFDrawingAnnotationsAdopted == true
        for index in 0..<source.pageCount {
            try source.forEachAnnotation(on: index + 1) { annotation, dictionary in
                guard let mark = ReaderPDFAnnotations.importedMark(annotation, in: dictionary,
                                                                  index: index, scope: book.generation) else { return }
                let hasGeometry = mark.callout != nil || mark.vertexShape != nil || mark.shapeStyle?.cloud != nil
                let adopt = adoptDrawings && (mark.kind == .ink || !inkOnly && (book.nativePDFAnnotationVersion == nil || mark.kind == .stamp))
                guard adopt || adoptGeometry && hasGeometry else { return }
                if try !database.hasRecordHistory(.pdfMark, id: mark.id) {
                    try database.save(mark, kind: .pdfMark, id: mark.id)
                } else if adoptGeometry, hasGeometry,
                          var saved = try database.read(.pdfMark, id: mark.id, as: ReaderPDFMark.self),
                          saved.bounds.size == annotation.bounds.size {
                    let previous = saved
                    if saved.callout == nil, let callout = mark.callout {
                        let dx = saved.bounds.minX - annotation.bounds.minX
                        let dy = saved.bounds.minY - annotation.bounds.minY
                        saved.callout = callout
                        saved.bounds = mark.bounds
                        if let moved = ReaderPDFAnnotations.transformingDrawing(saved, to: mark.bounds.offsetBy(dx: dx, dy: dy)) { saved = moved }
                        saved.textStyle = saved.textStyle ?? mark.textStyle
                    }
                    if saved.shapeStyle == nil { saved.shapeStyle = mark.shapeStyle }
                    if saved.vertexShape == nil { saved.vertexShape = mark.vertexShape }
                    if saved != previous && saved.hasValidGeometry { try database.save(saved, kind: .pdfMark, id: saved.id) }
                }
            }
        }
        recordCompletedAnnotationImport(in: &book)
    }

    private func recordCompletedAnnotationImport(in book: inout ReaderBook) {
        book.nativePDFAnnotationVersion = ReaderPDFAnnotations.originalVersion
        book.nativePDFDrawingAnnotationsAdopted = true
        book.nativePDFInkGeometryAdopted = true
        book.nativePDFShapeGeometryAdopted = true
    }

    // The catalog, citations and PDF revisions refer to immutable input bytes.
    // Keep those bytes separate from the user-facing PDF after the first Save.
    private struct PDFWriteback: Codable {
        // Missing in older records, which were opened as original-file edits.
        let revisionID: String?
        let original: ReaderFileIdentity
        let output: ReaderFileIdentity
        // Keep the imported version even when the file editor deletes a mark.
        // A matching library version must not recreate it on the next open.
        var annotations: [ReaderPDFEmbeddedAnnotation]?
    }

    private func pdfSaveDirectory(_ scope: ReaderBookGeneration) throws -> URL {
        guard scope.isValid else { throw ReaderFailure.invalidFormat }
        return try root().appending(path: "PDF Saves/\(scope.originalFilenameStem)", directoryHint: .isDirectory)
    }

    private func pdfWriteback(_ book: ReaderBook) throws -> PDFWriteback? {
        guard book.format == .pdf, let saved = try pdfWriteback(book.generation) else { return nil }
        guard saved.original == ReaderFileIdentity(book) else { throw ReaderFailure.invalidCloudData }
        return saved
    }

    private func pdfWriteback(_ scope: ReaderBookGeneration) throws -> PDFWriteback? {
        let record = try pdfSaveDirectory(scope).appending(path: "saved.json")
        guard FileManager.default.fileExists(atPath: record.path) else { return nil }
        let saved = try JSONDecoder().decode(PDFWriteback.self, from: Data(contentsOf: record))
        guard saved.original.fingerprint == scope.bookID, saved.original.isValid, saved.output.isValid else {
            throw ReaderFailure.invalidCloudData
        }
        return saved
    }

    private func pdfSaveSource(_ book: ReaderBook) throws -> ReaderImportSource {
        if let directSource {
            guard directFingerprint == book.id else { throw ReaderFailure.externalBookChanged }
            return directSource
        }
        if try store().bookFolderPath(for: book.generation) != nil {
            guard let linked = try linkedOriginal(for: book) else { throw ReaderBookFolder.Failure.unavailable }
            return linked.source
        }
        return ReaderImportSource(Self.fileURL(book, in: try root().appending(path: "Books")))
    }

    // A restored original may coexist with an older save receipt. Recognize it
    // by its full identity, and retain the receipt for save conflict protection.
    private func activePDFWriteback(_ book: ReaderBook) throws -> PDFWriteback? {
        guard let saved = try pdfWriteback(book) else { return nil }
        guard saved.output != saved.original, let source = try? pdfSaveSource(book),
              !ReaderBookFolder.placeholder(source.url) else { return saved }
        defer { withExtendedLifetime(source) {} }
        do {
            try verifyForReading(source.url, saved.original)
            return nil
        } catch is CancellationError { throw CancellationError() }
        catch { return saved }
    }

    private func savedPDFBase(_ book: ReaderBook) throws -> URL? {
        guard let saved = try activePDFWriteback(book) else { return nil }
        let source = try pdfSaveSource(book)
        defer { withExtendedLifetime(source) {} }
        try verifyForReading(source.url, saved.output)
        let base = try pdfSaveDirectory(book.generation).appending(path: "original.pdf")
        try verifyForReading(base, saved.original)
        return base
    }

    // The library reads its immutable base for citations. The independent file
    // editor must instead resume the last verified output written to disk.
    func independentPDFData(book: ReaderBook, original: URL) throws -> Data {
        try independentPDFEdition(book: book, original: original).data
    }

    func independentPDFEdition(book: ReaderBook, original: URL) throws -> (data: Data, prefix: Int?) {
        let current = try offlineBook(book.generation, partition: partitionRevision)
        guard current.format == .pdf, current.pdfRevisionID == book.pdfRevisionID else {
            throw ReaderFailure.pdfRevisionChanged
        }
        let saved = try activePDFWriteback(current)
        let source: ReaderImportSource?
        let url: URL
        let expected: ReaderFileIdentity
        if let saved, saved.revisionID == current.pdfRevisionID {
            let resolved = try pdfSaveSource(current)
            source = resolved
            url = resolved.url
            expected = saved.output
        } else if let id = current.pdfRevisionID {
            guard let revision = try pdfRevision(id, for: current.id) else { throw ReaderFailure.pdfRevisionChanged }
            source = nil
            url = try file(for: revision)
            expected = revision.file
        } else {
            source = nil
            url = try savedPDFBase(current) ?? original
            expected = ReaderFileIdentity(current)
        }
        defer { withExtendedLifetime(source) {} }
        try ReaderBookFolder.validateFile(url)
        // The URL can outlive an atomic replacement. Measure and hash the same
        // open file instead of consulting the URL's cached resource values.
        guard expected.isValid else { throw ReaderBookFolder.Failure.fileChanged }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var data = Data()
        while let part = try input.read(upToCount: 1 << 20), !part.isEmpty {
            try Task.checkCancellation()
            guard data.count + part.count <= expected.bytes else { throw ReaderBookFolder.Failure.fileChanged }
            data.append(part)
        }
        guard Self.pdfIdentity(data) == expected else { throw ReaderBookFolder.Failure.fileChanged }
        let edition: ReaderFileIdentity
        if let id = current.pdfRevisionID {
            guard let revision = try pdfRevision(id, for: current.id) else { throw ReaderFailure.pdfRevisionChanged }
            edition = revision.file
        } else { edition = ReaderFileIdentity(current) }
        if edition == expected { return (data, data.count) }
        guard edition.isValid, edition.bytes < data.count,
              Self.pdfIdentity(data.prefix(Int(edition.bytes))) == edition else { return (data, nil) }
        return (data, Int(edition.bytes))
    }

    struct IndependentAnnotationState: Sendable {
        fileprivate let manifest: [ReaderPDFEmbeddedAnnotation]
        fileprivate let versions: [String: String]
    }

    enum AnnotationIssue: Error, Equatable {
        case edition, pages, encrypted, manifest, identity, conflict, appearance, projection
        case originalAccess, records, permissions, nativeIdentity, nativeMapping, drawing, text, linked
        case collision, replacement, serialization, versions, writeback, storage
        case conversion(Int, ReaderPDFMark.Kind, ConversionFailure)

        enum ConversionFailure: String {
            case geometry, nativeStyle, image, unsupported, style, path, signature
        }

        // No annotation text, file path or user identifiers in diagnostics.
        var code: String {
            if case let .conversion(page, kind, failure) = self {
                return "p\(page)-\(kind.rawValue)-\(failure.rawValue)"
            }
            return String(describing: self)
        }
    }

    private func annotationVersions(_ scope: ReaderBookGeneration, in database: ReaderDatabase) throws -> [String: String] {
        var versions = [String: String]()
        for mark in try pdfMarks(for: scope, database: database) {
            versions[mark.id] = try database.pdfAnnotationVersion(mark.id) ?? ""
        }
        return versions
    }

    /// Project the library marks into an incremental copy. No file write occurs
    /// until the user saves. The immutable edition is still the page-ID authority.
    func independentPDFSnapshot(book: ReaderBook, original: URL) throws
        -> (data: Data, prefix: Int?, diskLength: Int, state: IndependentAnnotationState?, issue: AnnotationIssue?) {
        let (bytes, prefix) = try independentPDFEdition(book: book, original: original)
        let database = try store()
        let scope = book.generation
        let selected = try book.pdfRevisionID.flatMap { try pdfRevision($0, for: book.id) }
        let saved = try activePDFWriteback(book)
        let prior = saved?.revisionID == book.pdfRevisionID ? saved?.annotations : nil
        let fallback = prior ?? selected?.embeddedAnnotations ?? []
        let versions = try annotationVersions(scope, in: database)
        let clean = IndependentAnnotationState(manifest: [], versions: versions)
        func unavailable(_ reason: AnnotationIssue) -> (Data, Int?, Int, IndependentAnnotationState?, AnnotationIssue?) {
            (bytes, prefix, bytes.count, nil, reason)
        }
        guard let source = PDFCatalogSource(url: original, data: bytes) else { throw ReaderFailure.unsupportedPDFEdit }
        let exact = prefix == bytes.count
        let originalInput = exact && selected == nil
        if versions.isEmpty && fallback.isEmpty {
            if try !originalInput || source.isEncrypted || !source.inspection().hasLibraryAnnotations {
                return (bytes, prefix, bytes.count, clean, nil)
            }
        }
        guard let prefix else { return unavailable(.edition) }
        guard source.pageCount > 0, source.pageCount <= ReaderPDFRevision.maximumPages else { return unavailable(.pages) }
        guard !source.isEncrypted else { return unavailable(.encrypted) }
        var stage = AnnotationIssue.pages
        do {
            let ids: [String]
            if exact {
                ids = selected?.pages ?? ReaderPDFAnchor.originalPages(count: source.pageCount)
            } else {
                let indices = try PDFEditingDocument.sourcePageOrder(in: bytes, editionLength: prefix)
                ids = try indices.map { number in
                    guard let number else { return UUID().uuidString }
                    if let selected {
                        guard selected.pages.indices.contains(number - 1) else { throw ReaderFailure.unsupportedPDFEdit }
                        return selected.pages[number - 1]
                    }
                    return ReaderPDFAnchor.originalID(at: number - 1)
                }
            }
            let order = ReaderPDFPageOrder(ids)
            guard ids.count == source.pageCount, order.indices.count == ids.count else { return unavailable(.pages) }
            stage = .manifest
            let relevant = fallback.filter { order.indices[$0.pageID] != nil }
            guard ReaderPDFEmbeddedAnnotation.valid(relevant, on: order) else { return unavailable(.manifest) }
            var absent = [ReaderPDFEmbeddedAnnotation]()
            if prior != nil {
                // The file editor may have removed a library mark or an entire page.
                var present = Set<String>()
                for pageID in Set(relevant.map(\.pageID)) {
                    guard let index = order.indices[pageID] else { return unavailable(.pages) }
                    try source.forEachAnnotation(on: index + 1) { entry, _ in
                        if let name = entry.name { present.insert(name) }
                    }
                }
                absent = relevant.filter { !present.contains($0.name) }
            }
            let missing = Set(absent.map(\.id))
            let suppressed = absent.filter { versions[$0.id] == $0.version }
            let unindexed = exact && prior == nil && selected != nil && fallback.isEmpty
            stage = .writeback
            let reference = unindexed && saved != nil ? try savedPDFBase(book) ?? original : original
            // prepareReading returns a URL. Reacquire the folder bookmark while
            // comparing the immutable original with an older linked revision.
            stage = .originalAccess
            let lease = unindexed && saved == nil && directSource == nil ? try? linkedOriginal(for: book)?.source : nil
            defer { withExtendedLifetime(lease) {} }
            stage = .storage
            let snapshot = try database.transaction {
                stage = .projection
                guard let result = try snapshotPDFMarks(at: reference, order: order, scope: scope,
                    fallback: relevant.filter { !missing.contains($0.id) }, database: database,
                    originalInput: originalInput, verified: (source, bytes, Set(suppressed.map(\.id))),
                    unindexedRevision: unindexed, checking: { stage = $0 }) else {
                    // A failed projection must also roll back any assigned mark versions.
                    throw ReaderFailure.unsupportedPDFEdit
                }
                stage = .storage
                return result
            }
            stage = .versions
            let state = IndependentAnnotationState(manifest: snapshot.manifest + suppressed,
                                                  versions: try annotationVersions(scope, in: database))
            return (snapshot.bytes ?? bytes, prefix, bytes.count, state, nil)
        } catch is CancellationError { throw CancellationError() }
        catch let issue as AnnotationIssue { return unavailable(issue) }
        catch { return unavailable(stage) }
    }

    /// An explicit operation on a saved file. Use page objects to distinguish
    /// removing a page from deleting a mark on a page that still exists.
    func updateLibraryAnnotations(from data: Data, book: ReaderBook, original: URL,
                                  state: IndependentAnnotationState) throws -> Int {
        let disk = try independentPDFEdition(book: book, original: original)
        guard let prefix = disk.prefix, disk.data == data,
              var saved = try pdfWriteback(book), saved.revisionID == book.pdfRevisionID,
              saved.output == Self.pdfIdentity(data), let entries = saved.annotations,
              let catalog = PDFCatalogSource(url: original, data: data),
              try catalog.inspection().allowsEditing else { throw ReaderFailure.pdfRevisionChanged }
        let scope = book.generation
        let database = try store()
        guard state.versions == (try annotationVersions(scope, in: database)) else { throw ReaderFailure.pdfMarkChanged }
        let selected = try book.pdfRevisionID.flatMap { try pdfRevision($0, for: book.id) }
        let indices = try PDFEditingDocument.sourcePageOrder(in: data, editionLength: prefix)
        let changes: ReaderPDFAnnotationChanges
        do {
            changes = try ReaderPDFAnnotationChanges(catalog: catalog, scope: scope, indices: indices,
                selected: selected?.pages, entries: entries, versions: state.versions,
                marks: pdfMarks(for: scope, database: database)) { id in
                try database.pdfAnnotationVersion(id) != nil || database.read(.pdfMark, id: id, as: ReaderPDFMark.self) != nil
            }
        } catch ReaderPDFAnnotationChanges.Failure.invalid {
            throw ReaderFailure.unsupportedPDFEdit
        } catch ReaderPDFAnnotationChanges.Failure.conflict {
            throw ReaderFailure.pdfMarkChanged
        }
        let edits = changes.edits
        let embedded = changes.embedded
        guard !edits.isEmpty else { return 0 }
        let record = try pdfSaveDirectory(book.generation).appending(path: "saved.json")
        let previous = try Data(contentsOf: record)
        var written = false
        do {
            return try database.transaction {
                try applyPDFMarkEdits(edits, for: book.id, expectedGeneration: scope.number, database: database)
                var updated = [ReaderPDFEmbeddedAnnotation]()
                let changed = Set(edits.compactMap { ($0.before ?? $0.after)?.id })
                updated.append(contentsOf: entries.filter { !changed.contains($0.id) })
                for edit in edits {
                    try Task.checkCancellation()
                    guard let mark = edit.after else { continue }
                    let page = mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)
                    let version = try database.versionPDFAnnotation(mark.id)
                    updated.append(.init(id: mark.id, pageID: page, version: version, nativeOriginID: mark.nativeOriginID,
                                         embeddedID: embedded[mark.id]?.embeddedID))
                }
                saved.annotations = updated.sorted { $0.id < $1.id }
                try JSONEncoder().encode(saved).write(to: record, options: .atomic)
                written = true
                return edits.count
            }
        } catch {
            if written { try previous.write(to: record, options: .atomic) }
            throw error
        }
    }

    private static func pdfIdentity(_ bytes: Data) -> ReaderFileIdentity {
        ReaderFileIdentity(fingerprint: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
                           bytes: Int64(bytes.count))
    }

    func saveReadingPDF(_ data: Data, book: ReaderBook, revisionID: String?, pageCount: Int,
                        destination: URL? = nil, replacing baseline: Data? = nil,
                        annotations: IndependentAnnotationState? = nil, copyOnly: Bool = false) throws -> URL? {
        let current = try offlineBook(book.generation, partition: partitionRevision)
        guard current.pdfRevisionID == revisionID else { throw ReaderFailure.pdfRevisionChanged }
        if let annotations {
            guard baseline != nil, annotations.versions == (try annotationVersions(current.generation, in: store()))
            else { throw ReaderFailure.pdfRevisionChanged }
        }
        guard current.format == .pdf, pageCount > 0, data.count <= Self.maximumBookSize,
              let pdf = try? PDFDocumentRef(data: data), pdf.numberOfPages == pageCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let directory = try pdfSaveDirectory(current.generation)
        let source = try pdfSaveSource(current)
        let target = destination.map { ReaderImportSource($0) } ?? source
        defer { withExtendedLifetime((source, target)) {} }
        let replacesOriginal = target.url.standardizedFileURL.resolvingSymlinksInPath()
            == source.url.standardizedFileURL.resolvingSymlinksInPath()
        // Save As has no in-place baseline. Never let a linked original
        // (or a symlink to it) bypass the guarded Save path.
        if copyOnly && replacesOriginal { throw CocoaError(.fileWriteFileExists) }
        let output = Self.pdfIdentity(data)
        let expected = baseline.map(Self.pdfIdentity)
        let record = directory.appending(path: "saved.json")
        let base = directory.appending(path: "original.pdf")
        guard target.url.standardizedFileURL.resolvingSymlinksInPath() != base.standardizedFileURL.resolvingSymlinksInPath()
        else { throw ReaderFailure.unsupportedPDFEdit }
        var error: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: target.url, options: .forReplacing, error: &error) { url in
            result = Result {
                try Task.checkCancellation()
                guard replacesOriginal else {
                    try data.write(to: url, options: .atomic)
                    return
                }
                let previous = try pdfWriteback(current)
                let original = ReaderFileIdentity(current)
                if let expected {
                    // The first save of a revision starts from its immutable file.
                    // Later saves must match both the branch and its last output.
                    if let previous {
                        guard previous.revisionID == revisionID, previous.output == expected else {
                            throw ReaderFailure.pdfRevisionChanged
                        }
                    } else if let revisionID {
                        guard try pdfRevision(revisionID, for: current.id)?.file == expected else {
                            throw ReaderFailure.pdfRevisionChanged
                        }
                    } else if expected != original { throw ReaderFailure.pdfRevisionChanged }
                }
                try Self.verifyBookFile(url, previous?.output ?? original)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if previous == nil && !FileManager.default.fileExists(atPath: base.path) {
                    let stage = directory.appending(path: UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: stage) }
                    try FileManager.default.copyItem(at: url, to: stage)
                    try Self.verifyBookFile(stage, original)
                    try FileManager.default.moveItem(at: stage, to: base)
                }
                try Self.verifyBookFile(base, original)
                let encoder = JSONEncoder()
                try encoder.encode(PDFWriteback(revisionID: revisionID, original: original, output: output, annotations: annotations?.manifest)).write(to: record, options: .atomic)
                do {
                    try data.write(to: url, options: .atomic)
                } catch {
                    if let previous { try encoder.encode(previous).write(to: record, options: .atomic) }
                    else { try FileManager.default.removeItem(at: record) }
                    throw error
                }
            }
        }
        if let error { throw error }
        guard let result else { throw ReaderBookFolder.Failure.fileUnavailable }
        try result.get()
        return replacesOriginal ? nil : target.url
    }

    func file(for book: ReaderBook) throws -> URL {
        if let base = try savedPDFBase(book) { return base }
        if let directSource {
            guard book.id == directFingerprint else { throw ReaderFailure.missingBook }
            let url = directSource.url
            let (fingerprint, size) = try Self.hashBookFile(url)
            guard fingerprint == book.id, size == book.bytes else { throw ReaderFailure.externalBookChanged }
            return url
        }
        let hasLinkedOriginal = try store().bookFolderPath(for: book.generation) != nil
        if book.supersededByPDFOriginal != nil || !hasLinkedOriginal, let url = try managedOriginal(for: book) {
            try verifyForReading(url, ReaderFileIdentity(book))
            return url
        }
        guard let linked = try linkedOriginal(for: book) else { throw ReaderFailure.missingBook }
        let url = linked.source.url
        let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        guard status != .notDownloaded, FileManager.default.isReadableFile(atPath: url.path) else {
            // The asynchronous reading path can materialize the provider's file.
            throw ReaderFailure.missingBook
        }
        try verifyForReading(url, ReaderFileIdentity(book))
        return url
    }

    func originalForReading(_ book: ReaderBook) async throws -> URL {
        if let base = try savedPDFBase(book) { return base }
        if let directSource {
            guard book.id == directFingerprint else { throw ReaderFailure.missingBook }
            return try await directSource.coordinatedRead { url, checkCancellation in
                let (fingerprint, size) = try Self.hashBookFile(url, checkCancellation: checkCancellation)
                guard fingerprint == book.id, size == book.bytes else { throw ReaderFailure.externalBookChanged }
                return url
            }
        }
        let hasLinkedOriginal = try store().bookFolderPath(for: book.generation) != nil
        if book.supersededByPDFOriginal != nil || !hasLinkedOriginal, let url = try managedOriginal(for: book) {
            try verifyForReading(url, ReaderFileIdentity(book))
            return url
        }
        if book.originalFileUploaded == false, let expected = try expectedFile(book, revision: false),
           expected.reference == nil, let url = try await synchronizedFolderFile(expected, book: book) {
            return url
        }
        guard let linked = try linkedOriginal(for: book) else { throw ReaderFailure.missingBook }
        let partition = partitionRevision
        let identity = ReaderFileIdentity(book)
        let url = linked.source.url
        let cached = try? VerifiedFile(url, identity)
        let reuse = cached.map { isVerified(url, $0) } ?? false
        let (file, stamp) = try await linked.source.coordinatedRead { file, checkCancellation in
            try ReaderBookFolder.validateFile(file)
            let stamp = try VerifiedFile(file, identity)
            if !reuse || file != url || stamp != cached {
                let actual = try Self.hashBookFile(file, checkCancellation: checkCancellation)
                guard actual == (identity.fingerprint, identity.bytes), try VerifiedFile(file, identity) == stamp
                else { throw ReaderBookFolder.Failure.fileChanged }
            }
            return (file, stamp)
        }
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let database = try store()
        guard try !database.isClosed(book.generation) else { throw ReaderFailure.missingBook }
        guard try database.bookFolderBookmark(linked.location) == linked.bookmark,
              try database.bookFolderPath(for: book.generation) == ReaderBookFolder.Reference(linked.location, linked.relativePath).key else {
            throw ReaderBookFolder.Failure.fileUnavailable
        }
        guard try VerifiedFile(file, identity) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
        if verifiedFiles[file] != stamp { rememberVerification(file, stamp) }
        return file
    }

    func copyLinkedOriginalForBackup(_ book: ReaderBook, to destination: URL) async throws -> Bool {
        if let base = try savedPDFBase(book) {
            try FileManager.default.copyItem(at: base, to: destination)
            return true
        }
        guard let linked = try linkedOriginal(for: book) else { return false }
        try await linked.source.coordinatedRead { url, checkCancellation in
            try ReaderBookFolder.validateFile(url)
            let (fingerprint, size) = try Self.copyAndHash(source: url, destination: destination, checkCancellation: checkCancellation)
            guard fingerprint == book.id, size == book.bytes else { throw ReaderBookFolder.Failure.fileChanged }
        }
        return true
    }

    func copyLinkedRevisionForBackup(_ revision: ReaderPDFRevision, to destination: URL) async throws -> Bool {
        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
        return try await copyLinkedRevision(revision.id, scope: scope, identity: revision.file,
                                            required: revision.folderBacked == true, to: destination)
    }

    func copyLinkedEditionForBackup(_ edition: ReaderDerivedEPUB, to destination: URL) async throws -> Bool {
        try await copyLinkedRevision(edition.id, scope: edition.generation, identity: edition.file,
                                     required: edition.folderBacked == true, to: destination)
    }

    private func copyLinkedRevision(_ id: String, scope: ReaderBookGeneration, identity: ReaderFileIdentity,
                                    required: Bool, to destination: URL) async throws -> Bool {
        guard let ref = try revisionReference(id, scope: scope), let folder = try linkedBookFolder(ref.location) else {
            if required { throw ReaderBookFolder.Failure.fileUnavailable }
            return false
        }
        let partition = partitionRevision
        let url = try folder.file(ref.path)
        let source = ReaderImportSource(url, folderAccess: folder.access)
        try await source.coordinatedRead { file, check in
            try ReaderBookFolder.validateFile(file)
            guard try Self.copyAndHash(source: file, destination: destination, checkCancellation: check)
                    == (identity.fingerprint, identity.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
        }
        guard partition == partitionRevision, try store().bookFolderBookmark(ref.location) == folder.bookmark,
              try revisionReference(id, scope: scope)?.key == ref.key else { throw ReaderBookFolder.Failure.unavailable }
        return true
    }

    private func managedOriginal(for book: ReaderBook) throws -> URL? {
        guard book.generation.isValid else { throw ReaderFailure.invalidCloudData }
        guard try !store().isClosed(book.generation) else { throw ReaderFailure.missingBook }
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let url = Self.fileURL(book, in: directory)
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }

    func managedFileForCloudUpload(_ book: ReaderBook) throws -> URL {
        if let base = try savedPDFBase(book) { return base }
        guard let file = try managedOriginal(for: book) else { throw ReaderFailure.missingBook }
        return file
    }

    func pdfRevision(_ id: String, for bookID: String) throws -> ReaderPDFRevision? {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self),
              let revision = try database.read(.pdfRevision, id: id, as: ReaderPDFRevision.self),
              revision.bookID == bookID, (revision.libraryGeneration ?? 0) == book.generation.number else { return nil }
        return revision
    }

    func pdfRevisions(for bookID: String, includingRetired: Bool = false) throws -> [ReaderPDFRevision] {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self) else { return [] }
        return try database.read(.pdfRevision, as: ReaderPDFRevision.self)
            .filter {
                $0.bookID == bookID && ($0.libraryGeneration ?? 0) == book.generation.number
                    && (includingRetired || $0.retired != true || $0.id == book.pdfRevisionID)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func file(for revision: ReaderPDFRevision) throws -> URL {
        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
        guard try !store().isClosed(scope) else { throw ReaderFailure.missingBook }
        if let migrated = try migratedRevision(revision.id, file: revision.file, scope: scope) { return migrated }
        let url = try revisionFile(for: revision.file)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw ReaderFailure.missingBook }
        try verifyForReading(url, revision.file)
        return url
    }

    func citedBookEdition(for reference: ReaderAINoteReference) throws -> ReaderCitedBookEdition {
        try citedBookEdition(for: reference.citation)
    }

    func citedBookEdition(for reference: ReaderSourceCitation) throws -> ReaderCitedBookEdition {
        let database = try store()
        guard case .book(let scope, let revisionID) = reference.source, reference.source.isValid,
              let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
              book.removedAt == nil, try !database.isClosed(book.generation)
        else { throw ReaderAINoteCitationError.sourceUnavailable }
        let sameGeneration = book.generation == scope
        let archived = ReaderRestoredBookSource(generation: scope.number, revision: revisionID)
        let missing: ReaderAINoteCitationError = sameGeneration ? .editionUnavailable : .sourceUnavailable
        let content: ReaderCitedBookEdition.Content
        if let revisionID {
            if book.format == .pdf {
                let revisions = try pdfRevisions(for: book.id, includingRetired: true)
                let direct = sameGeneration ? revisions.filter { $0.id.lowercased() == revisionID } : []
                guard direct.count <= 1 else { throw missing }
                if let exact = direct.first {
                    content = .pdf(exact)
                } else {
                    let copies = revisions.filter { $0.restoredCitationSources?.contains(archived) == true }
                    guard let copy = copies.min(by: { $0.id < $1.id }),
                          copies.allSatisfy({ $0.file == copy.file && $0.pages == copy.pages }) else { throw missing }
                    content = .pdf(copy)
                }
            } else if book.format == .azw3 {
                let editions = try derivedEPUBs(for: book.generation)
                let direct = sameGeneration ? editions.filter { $0.id.lowercased() == revisionID } : []
                guard direct.count <= 1 else { throw missing }
                if let exact = direct.first {
                    content = .epub(exact)
                } else {
                    let copies = editions.filter { $0.restoredCitationSources?.contains(archived) == true }
                    guard let copy = copies.min(by: { $0.id < $1.id }),
                          copies.allSatisfy({ $0.file == copy.file }) else { throw missing }
                    content = .epub(copy)
                }
            } else {
                throw missing
            }
        } else {
            guard sameGeneration || book.restoredCitationSources?.contains(archived) == true
            else { throw ReaderAINoteCitationError.sourceUnavailable }
            content = .original
        }
        let edition = ReaderCitedBookEdition(book: book, content: content)
        guard reference.target.isValid else { throw ReaderAINoteCitationError.passageUnavailable }
        switch reference.target.anchor {
        case .pdf(let fingerprint, _), .pdfOCR(let fingerprint, _, _), .pdfPosition(let fingerprint, _, _):
            guard book.format == .pdf, fingerprint == edition.file.fingerprint else { throw ReaderAINoteCitationError.passageUnavailable }
        case .reflow(let location), .web(let location):
            guard book.format != .pdf, location.publicationRevision == edition.file.fingerprint
            else { throw ReaderAINoteCitationError.passageUnavailable }
        case .note:
            throw ReaderAINoteCitationError.passageUnavailable
        }
        return edition
    }

    func prepareCitedBookEdition(for reference: ReaderSourceCitation,
                                 refreshCatalog: @Sendable () async throws -> Void = {},
                                 download: @Sendable (OfflineFile) async throws -> Void) async throws -> ReaderPreparedBookCitation {
        let partition = partitionRevision
        guard reference.source.bookScope != nil, reference.source.isValid, reference.target.isValid,
              reference.target.belongs(to: reference.source) else { throw ReaderAINoteCitationError.passageUnavailable }
        let expected = try await resolveCitation(refreshCatalog: refreshCatalog) {
            try citedBookEdition(for: reference)
        }
        let lease = try acquireReadingLease(for: expected.book.generation)
        let file: URL
        do {
            try await ensureOfflineFile(citationFileRequest(expected), download: download)
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            file = try self.file(forCitation: expected)
        } catch {
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            switch error {
            case ReaderFailure.cloudAccountChanged: throw error
            case ReaderFailure.invalidCloudData: throw ReaderAINoteCitationError.invalidFile
            default: throw ReaderAINoteCitationError.fileUnavailable
            }
        }
        try await Self.verifyCitedBookFile(file, identity: expected.file)
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let resolved = try citedBookEdition(for: reference)
        guard expected.matchesVersion(of: resolved) else { throw ReaderAINoteCitationError.editionUnavailable }
        return ReaderPreparedBookCitation(edition: resolved, file: file, lease: lease)
    }

    @concurrent
    static func verifyCitedBookFile(_ url: URL, identity: ReaderFileIdentity) async throws {
        let (fingerprint, size) = try hashBookFile(url)
        guard fingerprint == identity.fingerprint, size == identity.bytes else { throw ReaderAINoteCitationError.invalidFile }
    }

    func prepareCitedNote(for target: ReaderAICitationTarget,
                          refreshCatalog: @Sendable () async throws -> Void) async throws -> ReaderCitedNote {
        try await resolveCitation(refreshCatalog: refreshCatalog) { try citedNote(for: target) }
    }

    private func resolveCitation<Value>(refreshCatalog: @Sendable () async throws -> Void,
                                        read: () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        do {
            return try read()
        } catch let error as ReaderAINoteCitationError {
            switch error {
            case .sourceUnavailable, .editionUnavailable, .noteUnavailable: break
            default: throw error
            }
            let partition = partitionRevision
            do {
                try await refreshCatalog()
            } catch is CancellationError {
                throw CancellationError()
            } catch ReaderFailure.cloudAccountChanged {
                throw ReaderFailure.cloudAccountChanged
            } catch {
                // Even a partial catalog pull can commit the page containing this revision.
            }
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            return try read()
        }
    }

    func citedNote(for target: ReaderAICitationTarget) throws -> ReaderCitedNote {
        guard target.isValid, case .note(let anchor) = target.anchor else {
            throw ReaderAINoteCitationError.passageUnavailable
        }
        let database = try store()
        guard try database.notePhase(anchor.noteID) != .retired else { throw ReaderAINoteCitationError.noteDeleted }
        guard let revision = try database.read(.noteRevision, id: anchor.revisionID.uuidString, as: ReaderNoteRevision.self) else {
            throw ReaderAINoteCitationError.noteUnavailable
        }
        try revision.validate()
        guard let range = anchor.resolve(in: revision), let text = String(data: revision.source[range], encoding: .utf8),
              target.matches(text) else { throw ReaderAINoteCitationError.passageUnavailable }
        return ReaderCitedNote(revision: revision, sourceBytes: range)
    }

    private func pdfDestination(_ scope: ReaderBookGeneration) throws -> ReaderPendingPDFEdit.Destination {
        let database = try store()
        let key = try database.bookFolderPath(for: scope)
        let reference = try key.map(ReaderBookFolder.Reference.init(key:))
        let location = try reference.map { try isHomeBook($0) ? ReaderBookFolder.home : $0.location }
        guard let location else {
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, try directSource != nil || book.originalFileUploaded != false ||
                  managedOriginal(for: book) != nil else { throw ReaderBookFolder.Failure.unavailable }
            return .init(location: nil, bookmarkDigest: nil)
        }
        // The writable home is a workspace bookmark, not a category row.
        let writable = try location.isEmpty ? database.inboxEnabled()
            : location == ReaderBookFolder.home || database.categoryLocations().contains { $0.id == location && $0.writable }
        guard writable,
              let bookmark = try database.bookFolderBookmark(location) else {
            throw ReaderBookFolder.Failure.unavailable
        }
        return .init(location: location, bookmarkDigest: Data(SHA256.hash(data: bookmark)))
    }

    private func publishPDFFile(_ file: ReaderFileIdentity, from source: URL, operation: UUID,
                                scope: ReaderBookGeneration, destination: ReaderPendingPDFEdit.Destination) throws
        -> ReaderBookFolder.Reference? {
        guard try pdfDestination(scope) == destination else { throw ReaderBookFolder.Failure.unavailable }
        guard let location = destination.location else { return nil }
        guard let folder = try linkedBookFolder(location),
              Data(SHA256.hash(data: folder.bookmark)) == destination.bookmarkDigest else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let path = try publishInbox(source, in: folder.access.url, useInbox: false, revisions: true,
                                         name: file.fingerprint + ".pdf", format: .pdf,
                                         fingerprint: file.fingerprint, size: file.bytes, operation: operation) { _ in }
        try Self.verifyBookFile(folder.file(path), file)
        return .init(location, path)
    }

    private func registerPDFFile(_ revision: inout ReaderPDFRevision, scope: ReaderBookGeneration,
                                 destination: ReaderPendingPDFEdit.Destination,
                                 reference: ReaderBookFolder.Reference?, database: ReaderDatabase) throws {
        try Task.checkCancellation()
        guard try pdfDestination(scope) == destination, reference?.location == destination.location else {
            throw ReaderBookFolder.Failure.unavailable
        }
        if let reference {
            revision.folderBacked = true
            try database.locateRevision(revision.id, scope: scope, reference: reference)
        }
        try database.save(revision, kind: .pdfRevision, id: revision.id)
    }

    func savePDFRevision(from source: URL, bookID: String, expectedParent: String?, pages: [String],
                         expectedGeneration: Int = 0, expectedFile: ReaderFileIdentity? = nil)
        throws -> ReaderPDFRevision {
        try savePDFRevision(from: source, bookID: bookID, expectedParent: expectedParent, pages: pages,
                            expectedGeneration: expectedGeneration, expectedFile: expectedFile, repairAnnotations: nil)
    }

    private func savePDFRevision(from source: URL, bookID: String, expectedParent: String?, pages: [String],
                                 expectedGeneration: Int, expectedFile: ReaderFileIdentity?,
                                 repairAnnotations: [ReaderPDFEmbeddedAnnotation]?) throws -> ReaderPDFRevision {
        let directory = try revisionDirectory()
        let stage = directory.appending(path: ".\(UUID().uuidString).revision")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (fingerprint, size) = try Self.copyAndHash(source: source, destination: stage)
        let file = ReaderFileIdentity(fingerprint: fingerprint, bytes: size)
        if let expectedFile, file != expectedFile { throw ReaderBookFolder.Failure.fileChanged }
        try Self.checkEditableSnapshot(stage, pages: pages, manifest: repairAnnotations ?? [])
        try Task.checkCancellation()
        let target = try revisionFile(for: file)
        let database = try store()
        let scope = ReaderBookGeneration(bookID: bookID, number: expectedGeneration)
        let operation = UUID()
        let current = try offlineBook(scope, partition: partitionRevision)
        guard current.format == .pdf, current.pdfRevisionID == expectedParent else { throw ReaderFailure.pdfRevisionChanged }
        let destination = try pdfDestination(scope)
        let ref = try publishPDFFile(file, from: stage, operation: operation, scope: scope, destination: destination)
        var published = false
        do {
            return try database.transaction {
                guard var book = try database.read(.book, id: bookID, as: ReaderBook.self),
                      book.format == .pdf, book.removedAt == nil, book.generation.number == expectedGeneration
                else { throw ReaderFailure.missingBook }
                guard book.pdfRevisionID == expectedParent else { throw ReaderFailure.pdfRevisionChanged }
                if repairAnnotations != nil, try database.pendingPDFEdits(for: bookID).contains(where: { $0.scope == scope }) {
                    throw ReaderFailure.pdfRevisionChanged
                }
                if ref == nil {
                    if !FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.moveItem(at: stage, to: target)
                        published = true
                    }
                    try Self.checkPDFEditFile(target, identity: file)
                }
                var revision = ReaderPDFRevision(id: operation.uuidString, bookID: bookID, parentID: expectedParent,
                                                  file: file, pages: pages, createdAt: Date(),
                                                  libraryGeneration: book.libraryGeneration)
                if let repairAnnotations, !repairAnnotations.isEmpty { revision.embeddedAnnotations = repairAnnotations }
                try registerPDFFile(&revision, scope: scope, destination: destination, reference: ref, database: database)
                book.pdfRevisionID = revision.id
                try database.save(book, kind: .book, id: bookID)
                return revision
            }
        } catch {
            if published { try? FileManager.default.removeItem(at: target) }
            throw error
        }
    }

    func pendingPDFEdits(for bookID: String? = nil) throws -> [ReaderPendingPDFEdit] {
        try store().pendingPDFEdits(for: bookID)
    }

    /// Only use this path when the complete live field set survives an independent round trip.
    static func writeTextForm(_ values: [String: String], from source: URL, expected: ReaderFileIdentity,
                              to output: URL) async throws -> Bool {
        try Task.checkCancellation()
        let data = try Data(contentsOf: source)
        guard data.count == expected.bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected.fingerprint
        else { throw ReaderFailure.externalBookChanged }
        let result: Data
        do {
            let editor = try PDFEditingDocument(data: data)
            let snapshot = try await editor.formSnapshot()
            guard !values.isEmpty, values.keys == snapshot.values.keys else { return false }
            let changes = values.filter { snapshot.writable.contains($0.key) && snapshot.values[$0.key] != $0.value }
            if !changes.isEmpty {
                try await editor.apply(snapshot.edits(changes), expected: editor.revision)
            }
            result = await editor.data
        } catch is CancellationError { throw CancellationError() }
        catch { return false }
        // A mismatch after writing must never trigger another serializer.
        let reopened = try await PDFEditingDocument(data: result).formSnapshot()
        guard reopened.values == values else { throw ReaderFailure.unsupportedPDFEdit }
        try Task.checkCancellation()
        try result.write(to: output, options: .atomic)
        return true
    }

    func queuePDFEdit(_ command: ReaderPDFEditing.Command, input: URL, inserted: URL?, scope: ReaderBookGeneration,
                      expectedParent: String?, pages: [String], fallback: [ReaderPDFEmbeddedAnnotation] = [],
                      expectedInput: ReaderFileIdentity? = nil)
        throws -> ReaderPendingPDFEdit {
        guard scope.isValid, command.needsInsertedDocument == (inserted != nil) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let database = try store()
        let id = UUID()
        let directory = try pendingPDFEditDirectory(id)
        do {
            return try database.transaction {
                guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                      book.generation == scope, book.format == .pdf, book.removedAt == nil
                else { throw ReaderFailure.missingBook }
                guard book.pdfRevisionID == expectedParent else { throw ReaderFailure.pdfRevisionChanged }
                guard try database.pendingPDFEdits(for: scope.bookID).isEmpty else { throw ReaderFailure.pdfEditPending }
                let order = ReaderPDFPageOrder(pages)
                if !fallback.isEmpty {
                    guard let parent = expectedParent, let revision = try pdfRevision(parent, for: book.id),
                          Set(fallback).isSubset(of: Set(revision.embeddedAnnotations ?? [])),
                          ReaderPDFEmbeddedAnnotation.valid(fallback, on: order)
                    else { throw ReaderFailure.unsupportedPDFEdit }
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let inputTarget = directory.appending(path: ReaderPendingPDFEdit.inputName)
                let (hash, length) = try Self.copyAndHash(source: input, destination: inputTarget)
                if let expectedInput, expectedInput != ReaderFileIdentity(fingerprint: hash, bytes: length) {
                    throw ReaderFailure.externalBookChanged
                }
                let manifest: [ReaderPDFEmbeddedAnnotation]
                var identity: ReaderFileIdentity
                try Self.checkEditableSnapshot(inputTarget, pages: pages, command: command)
                let originalInput = expectedParent == nil && fallback.isEmpty && hash == book.id && length == book.bytes
                    && book.nativePDFAnnotationVersion == ReaderPDFAnnotations.originalVersion
                    && book.nativePDFDrawingAnnotationsAdopted == true && book.nativePDFInkGeometryAdopted == true
                    && book.nativePDFShapeGeometryAdopted == true
                    && pages == ReaderPDFAnchor.originalPages(count: pages.count)
                let reference = !originalInput && expectedInput == nil && book.nativePDFDrawingAnnotationsAdopted == true
                    ? try? file(for: book) : nil
                guard let snapshot = try snapshotPDFMarks(at: inputTarget, order: order, scope: scope,
                    fallback: fallback, database: database, originalInput: originalInput, reference: reference)
                else { throw ReaderFailure.unsupportedPDFEdit }
                manifest = snapshot.manifest
                if let data = snapshot.bytes {
                    try data.write(to: inputTarget, options: .atomic)
                    try Self.syncPDFEditFile(inputTarget)
                    let (digest, size) = try Self.hashBookFile(inputTarget)
                    identity = .init(fingerprint: digest, bytes: size)
                } else {
                    identity = .init(fingerprint: hash, bytes: length)
                }
                if command.hasPreparedPageContent {
                    switch command {
                    case .resize(let ids, let size):
                        try ReaderPDFRevision.resizePages(ids, in: pages, to: size, file: inputTarget)
                    case .translate(let group):
                        guard let index = pages.firstIndex(of: group.pageID) else { throw ReaderFailure.unsupportedPDFEdit }
                        try ReaderPDFPageContent.translate(group, on: index, into: inputTarget)
                    case .bodyText(let body):
                        guard let index = pages.firstIndex(of: body.pageID) else { throw ReaderFailure.unsupportedPDFBodyText }
                        try ReaderPDFBodyText.write(body, on: index, into: inputTarget)
                    case .image(let image):
                        guard let index = pages.firstIndex(of: image.region.pageID) else { throw ReaderFailure.unsupportedPDFEdit }
                        try ReaderPDFPageContent.writeImage(image, on: index, into: inputTarget)
                    default: throw ReaderFailure.unsupportedPDFEdit
                    }
                    try Self.syncPDFEditFile(inputTarget)
                    let (digest, size) = try Self.hashBookFile(inputTarget)
                    identity = .init(fingerprint: digest, bytes: size)
                }
                let insertedFile = try inserted.map { source in
                    let target = directory.appending(path: ReaderPendingPDFEdit.insertedName)
                    let (hash, bytes) = try Self.copyAndHash(source: source, destination: target)
                    guard let document = PDFCatalogSource(url: target), try document.inspection().allowsEditing,
                          document.pageCount > 0,
                          pages.count + document.pageCount <= ReaderPDFRevision.maximumPages
                    else { throw ReaderFailure.unsupportedPDFEdit }
                    return ReaderFileIdentity(fingerprint: hash, bytes: bytes)
                }
                var edit = ReaderPendingPDFEdit(id: id, scope: scope, parentID: expectedParent, command: command,
                                                pages: pages, input: identity, inserted: insertedFile, createdAt: Date(),
                                                embeddedAnnotations: manifest.isEmpty ? nil : manifest)
                edit.destination = try pdfDestination(scope)
                try database.queuePDFEdit(edit)
                return edit
            }
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private func snapshotPDFMarks(at url: URL, order: ReaderPDFPageOrder, scope: ReaderBookGeneration,
                                  fallback: [ReaderPDFEmbeddedAnnotation], database: ReaderDatabase,
                                  originalInput: Bool, reference: URL? = nil,
                                  verified: (source: PDFCatalogSource, data: Data, suppressed: Set<String>)? = nil,
                                  unindexedRevision: Bool = false, checking: (AnnotationIssue) -> Void = { _ in })
        throws -> (manifest: [ReaderPDFEmbeddedAnnotation], bytes: Data?)? {
        // Background export callers use nil to decline a projection. The
        // independent reader must retain the failure reason across rollback.
        func declined(_ issue: AnnotationIssue) throws -> (manifest: [ReaderPDFEmbeddedAnnotation], bytes: Data?)? {
            if verified != nil { throw issue }
            return nil
        }
        checking(.records)
        let records = try pdfAnnotationPresentation(for: scope, embedded: fallback, database: database)
        var presentation = records
        var retained = [ReaderPDFEmbeddedAnnotation]()
        if let verified {
            let previous = Dictionary(uniqueKeysWithValues: fallback.map { ($0.id, $0) })
            var changes = [ReaderPDFMark]()
            for mark in records.marks {
                let pageID = mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)
                guard order.indices[pageID] != nil, !verified.suppressed.contains(mark.id) else { continue }
                if let entry = previous[mark.id], entry.pageID == pageID,
                   try database.pdfAnnotationVersion(mark.id) == entry.version {
                    retained.append(entry)
                } else { changes.append(mark) }
            }
            presentation = .init(marks: changes, waitingFor: records.waitingFor.union(retained.map(\.id)),
                                 committedWhileWaiting: records.committedWhileWaiting)
        }
        if reference == nil && !originalInput && presentation.marks.isEmpty && fallback.isEmpty { return ([], nil) }
        checking(.manifest)
        guard let source = verified?.source ?? PDFCatalogSource(url: url),
              try Self.verifiesManifest(fallback, pages: order.ids, source: source) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        checking(.permissions)
        let inspection = try source.inspection()
        if presentation.marks.isEmpty && fallback.isEmpty && !inspection.hasLibraryAnnotations { return ([], nil) }
        guard inspection.allowsEditing else { return try declined(.permissions) }
        var manifest = fallback.filter { presentation.waitingFor.contains($0.id) }
        var removing = [String: Int]()
        for entry in fallback where !presentation.waitingFor.contains(entry.id) {
            guard let index = order.indices[entry.pageID] else { throw ReaderFailure.unsupportedPDFEdit }
            removing[entry.name] = index + 1
        }
        checking(.nativeMapping)
        var native = [PDFNativeSnapshot]()
        var handled = Set<String>()
        let imported = presentation.marks.filter {
            $0.nativeOriginID != nil && order.indices[$0.pageID ?? ReaderPDFAnchor.originalID(at: $0.pageIndex)] != nil
        }
        let referenceBytes = try reference.map { url in
            let data = try Data(contentsOf: url)
            guard Self.pdfIdentity(data).fingerprint == scope.bookID else { throw ReaderFailure.externalBookChanged }
            return data
        }
        let base = referenceBytes.flatMap { PDFCatalogSource(url: url, data: $0) }
        var artwork = [String: (page: Int, index: Int)]()
        if ((originalInput || base != nil) && inspection.hasLibraryAnnotations) || !imported.isEmpty {
            let live = Dictionary(uniqueKeysWithValues: imported.map { ($0.id, $0) })
            let prior = Dictionary(uniqueKeysWithValues: fallback.filter { $0.nativeOriginID != nil }.map { ($0.name, $0) })
            let priorPages = Set(prior.values.map(\.pageID))
            // Older standalone revisions can carry the library /NM but no manifest.
            // Recover only a unique, unchanged mark from this exact book generation.
            var unindexed = [String: Int]()
            if verified != nil, !originalInput, fallback.isEmpty {
                for mark in imported {
                    guard let origin = mark.nativeOriginID, let pageID = mark.pageID,
                          let index = order.indices[pageID],
                          ReaderPDFMark.nativeID(origin, for: scope) == mark.id else { throw AnnotationIssue.nativeIdentity }
                    unindexed[mark.id] = index + 1
                }
                guard try source.verifiesSnapshot(unindexed) else { throw AnnotationIssue.identity }
            }
            let unindexedPages = Set(unindexed.values)
            var initialMarks = [String: ReaderPDFMark]()
            if unindexedRevision, !unindexed.isEmpty {
                // An older revision can contain file-only edits. Compare the live
                // records with the immutable original, never with the last save.
                let data: Data
                do { data = try Data(contentsOf: url) }
                catch { throw AnnotationIssue.originalAccess }
                if Self.pdfIdentity(data).fingerprint == scope.bookID,
                   let original = PDFCatalogSource(url: url, data: data) {
                    for page in Set(imported.map(\.pageIndex)) where (0..<original.pageCount).contains(page) {
                        try original.forEachAnnotation(on: page + 1) { record, dictionary in
                            if let initial = ReaderPDFAnnotations.importedMark(record, in: dictionary, index: page, scope: scope),
                               live[initial.id] != nil { initialMarks[initial.id] = initial }
                        }
                    }
                }
            }
            for (index, pageID) in order.ids.enumerated() {
                guard originalInput || base != nil || priorPages.contains(pageID) || unindexedPages.contains(index + 1),
                      let original = ReaderPDFAnchor.originalIndex(of: pageID) else { continue }
                // Window exports can round Rect coordinates. Only adopt a drawing
                // after matching it against the immutable book on the same page.
                var originals = [String: PDFCatalogAnnotation]()
                if let base, original < base.pageCount {
                    try base.forEachAnnotation(on: original + 1) { record, dictionary in
                        originals[record.identity] = record
                        guard record.subtype == "Stamp", dictionary["AP"]?.keys != nil,
                              let old = ReaderPDFAnnotations.importedMark(record, in: dictionary, index: original, scope: scope),
                              let current = live[old.id], current.stamp == old.stamp else { return }
                        artwork[old.id] = (original + 1, record.index)
                    }
                }
                var unsupported = false
                try source.forEachAnnotation(on: index + 1) { record, dictionary in
                    guard !unsupported else { return }
                    if let name = record.name, unindexed[name] == index + 1, let mark = live[name] {
                        guard var embedded = ReaderPDFAnnotations.importedMark(record, in: dictionary, index: original, scope: scope)
                        else { return }
                        embedded.id = name
                        embedded.nativeOriginID = mark.nativeOriginID
                        guard embedded.kind == mark.kind, embedded.pageID == mark.pageID,
                              handled.insert(name).inserted else { throw AnnotationIssue.identity }
                        // Without a manifest, only project a library change when the
                        // file still agrees with the authenticated original.
                        if embedded != mark, initialMarks[name] != mark {
                            guard let initial = initialMarks[name] else { throw AnnotationIssue.edition }
                            guard initial == embedded else { throw AnnotationIssue.conflict }
                            let retained = ReaderPDFAnnotations.nativeSnapshot(from: embedded, to: mark,
                                                                               record: record, page: index + 1, dictionary: dictionary)
                            guard let change = try retained ?? ReaderPDFAnnotations.redrawSnapshot(
                                from: embedded, to: mark, record: record, page: index + 1)
                            else { throw AnnotationIssue.appearance }
                            native.append(change)
                        }
                        manifest.append(.init(id: name, pageID: pageID, version: try database.versionPDFAnnotation(name),
                                              nativeOriginID: mark.nativeOriginID))
                        return
                    }
                    let previous = record.name.flatMap { prior[$0] }
                    if !originalInput && previous?.pageID != pageID {
                        guard let origin = originals[record.identity] else { return }
                        guard origin.subtype == record.subtype, origin.contents == record.contents,
                              abs(origin.bounds.minX - record.bounds.minX) <= 0.002,
                              abs(origin.bounds.maxX - record.bounds.maxX) <= 0.002,
                              abs(origin.bounds.minY - record.bounds.minY) <= 0.002,
                              abs(origin.bounds.maxY - record.bounds.maxY) <= 0.002 else {
                            // A reused position in an unnamed array is not proof of identity.
                            if record.name != nil && record.identity.hasPrefix("name:") {
                                throw ReaderFailure.unsupportedPDFEdit
                            }
                            return
                        }
                    }
                    guard var old = ReaderPDFAnnotations.importedMark(record, in: dictionary, index: original, scope: scope)
                    else { return }
                    if let previous {
                        old.id = previous.id
                        old.nativeOriginID = previous.nativeOriginID
                    }
                    guard !presentation.waitingFor.contains(old.id) else { return }
                    guard let mark = live[old.id] else {
                        // Only a known tombstone can remove an original. A missing cloud record may still arrive.
                        if previous == nil, originalInput || base != nil, try database.pdfAnnotationVersion(old.id) != nil {
                            native.append(.init(page: index + 1, original: record, identifier: nil))
                        }
                        return
                    }
                    guard mark.nativeOriginID == old.nativeOriginID, mark.pageID == pageID,
                          handled.insert(mark.id).inserted else { throw ReaderFailure.unsupportedPDFEdit }
                    artwork.removeValue(forKey: mark.id)
                    let version = try database.versionPDFAnnotation(mark.id)
                    if let previous {
                        removing.removeValue(forKey: previous.name)
                        if previous.version == version {
                            manifest.append(previous)
                            return
                        }
                    }
                    let retained = ReaderPDFAnnotations.nativeSnapshot(from: old, to: mark, record: record, page: index + 1, dictionary: dictionary)
                    guard let change = try retained ?? ReaderPDFAnnotations.redrawSnapshot(
                        from: old, to: mark, record: record, page: index + 1) else {
                        unsupported = true
                        return
                    }
                    native.append(change)
                    manifest.append(.init(id: mark.id, pageID: pageID, version: version, nativeOriginID: mark.nativeOriginID))
                }
                if unsupported { return try declined(.appearance) }
            }
            guard handled.count == imported.count || base != nil else { return try declined(.nativeMapping) }
        }
        var adding = [PDFSnapshotAnnotation]()
        for mark in presentation.marks where !handled.contains(mark.id) {
            try Task.checkCancellation()
            let pageID = mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)
            guard let index = order.indices[pageID] else { continue }
            let item: PDFSnapshotAnnotation?
            let page = index + 1
            checking(.drawing)
            do {
                if mark.nativeOriginID != nil {
                    // Ink signatures carry their own paths. Only stamp signatures need imported artwork.
                    guard mark.kind != .stamp || !mark.isHandwrittenSignature || artwork[mark.id] != nil else {
                        return try declined(.conversion(page, mark.kind, .signature))
                    }
                    item = try ReaderPDFAnnotations.rebuiltSnapshot(mark, page: page)
                } else {
                    item = try ReaderPDFAnnotations.independentSnapshot(mark, page: page)
                }
            } catch let error as PDFUnsupported where verified != nil {
                let failure: AnnotationIssue.ConversionFailure
                switch error.description {
                case "stamp image dimensions": failure = .image
                case "stamp label or style", "text box style", "drawing style": failure = .style
                case "arrow geometry", "drawing vertices", "drawing path budget", "empty or oversized drawing": failure = .path
                default: failure = .unsupported
                }
                throw AnnotationIssue.conversion(page, mark.kind, failure)
            }
            guard let item else {
                let failure: AnnotationIssue.ConversionFailure
                if !mark.hasValidGeometry { failure = .geometry }
                else if mark.nativeStyle != nil { failure = .nativeStyle }
                else if mark.signatureAppearance != nil || mark.stamp?.image != nil { failure = .image }
                else { failure = .unsupported }
                return try declined(.conversion(page, mark.kind, failure))
            }
            adding.append(item)
            checking(.versions)
            manifest.append(.init(id: mark.id, pageID: pageID, version: try database.versionPDFAnnotation(mark.id),
                                  nativeOriginID: mark.nativeOriginID))
        }
        checking(.manifest)
        guard ReaderPDFEmbeddedAnnotation.valid(manifest, on: order) else { throw ReaderFailure.unsupportedPDFEdit }
        if removing.isEmpty && adding.isEmpty && native.isEmpty { return (manifest, nil) }
        checking(.serialization)
        let input = try verified?.data ?? Data(contentsOf: url)
        let result: Data
        let histories = ReaderPDFAnnotations.reviewHistoriesForExport(presentation.marks, order: order)
        do {
            let stamps = artwork.isEmpty ? nil : referenceBytes.map { (data: $0, entries: artwork) }
            result = try PDFEditingDocument.snapshotting(input, removing: removing, adding: adding,
                native: native, reviewHistories: histories, detachReplies: true, stampSource: stamps)
        }
        catch is CancellationError { throw CancellationError() }
        catch is PDFNativeSnapshot.UnsupportedText { return try declined(.text) }
        catch is PDFNativeSnapshot.LinkedAnnotation where verified != nil { throw AnnotationIssue.linked }
        catch let error as PDFUnsupported where verified != nil {
            switch error.description {
            case "snapshot collision": throw AnnotationIssue.collision
            case "snapshot mismatch", "native snapshot mismatch", "missing snapshot": throw AnnotationIssue.replacement
            default: throw AnnotationIssue.serialization
            }
        }
        catch { throw ReaderFailure.unsupportedPDFEdit }
        return (manifest.sorted { $0.id < $1.id }, result)
    }

    func commitPDFEdit(_ edit: ReaderPendingPDFEdit) throws -> ReaderPDFEditResult {
        do {
            // Earlier builds kept failed outline changes for manual retry.
            if edit.editsOutline && edit.requiresManualRetry == true { throw ReaderFailure.unsupportedPDFEdit }
            return try commitQueuedPDFEdit(edit)
        } catch ReaderFailure.unsupportedPDFEdit where edit.editsOutline {
            // An unsupported rewrite cannot succeed on replay. Only discard this
            // operation, leaving the selected revision and unrelated edits intact.
            try discardPDFEdit(edit)
            throw ReaderFailure.unsupportedPDFEdit
        }
    }

    private func commitQueuedPDFEdit(_ edit: ReaderPendingPDFEdit) throws -> ReaderPDFEditResult {
        let database = try store()
        let id = edit.id.uuidString
        let prepared: ReaderPendingPDFEdit? = try database.transaction {
            if try database.read(.pdfRevision, id: id, as: ReaderPDFRevision.self) != nil { return nil }
            _ = try bookForPDFEdit(edit, database: database)
            guard var pending = try database.pendingPDFEdits(for: edit.scope.bookID).first, pending.id == edit.id
            else { throw ReaderFailure.pdfRevisionChanged }
            if let parent = pending.parentID,
               try pdfRevision(parent, for: pending.scope.bookID) == nil { throw ReaderFailure.missingBook }
            if pending.destination == nil { pending.destination = try pdfDestination(pending.scope) }
            pending.prepared = try preparePDFEdit(pending)
            try database.updatePDFEdit(pending)
            return pending
        }
        // Coordinate provider writes outside the database lock. The durable queue
        // retains the output and operation ID until the mapping transaction succeeds.
        var reference: ReaderBookFolder.Reference?
        if let prepared, let revision = prepared.prepared, let destination = prepared.destination {
            let output = try pendingPDFEditDirectory(prepared.id).appending(path: ReaderPendingPDFEdit.outputName)
            reference = try publishPDFFile(revision.file, from: output, operation: prepared.id,
                                           scope: prepared.scope, destination: destination)
        }
        return try database.transaction {
            try Task.checkCancellation()
            var book = try bookForPDFEdit(edit, database: database)
            if let saved = try database.read(.pdfRevision, id: id, as: ReaderPDFRevision.self) {
                guard saved.bookID == book.id, (saved.libraryGeneration ?? 0) == edit.scope.number,
                      saved.parentID == edit.parentID else { throw ReaderFailure.invalidCloudData }
                return .init(revision: saved, selected: book.pdfRevisionID == id)
            }
            guard let pending = try database.pendingPDFEdits(for: book.id).first, pending.id == edit.id,
                  var revision = pending.prepared, revision == prepared?.prepared,
                  let destination = pending.destination, destination == prepared?.destination
            else { throw ReaderFailure.pdfRevisionChanged }
            if reference == nil {
                let target = try revisionFile(for: revision.file)
                if !FileManager.default.fileExists(atPath: target.path) {
                    let output = try pendingPDFEditDirectory(pending.id).appending(path: ReaderPendingPDFEdit.outputName)
                    try Self.installPreparedRevision(from: output, to: target)
                }
                try Self.checkPDFEditFile(target, identity: revision.file)
            }
            try registerPDFFile(&revision, scope: edit.scope, destination: destination,
                                reference: reference, database: database)
            let select = book.pdfRevisionID == revision.parentID
            if select {
                book.pdfRevisionID = id
                try database.save(book, kind: .book, id: book.id)
            }
            try database.finishPDFEdit(pending)
            return .init(revision: revision, selected: select)
        }
    }

    private func bookForPDFEdit(_ edit: ReaderPendingPDFEdit, database: ReaderDatabase) throws -> ReaderBook {
        guard let book = try database.read(.book, id: edit.scope.bookID, as: ReaderBook.self),
              book.generation == edit.scope, try !database.isClosed(edit.scope), book.removedAt == nil
        else { throw ReaderFailure.missingBook }
        return book
    }

    func discardPDFEdit(_ edit: ReaderPendingPDFEdit) throws {
        let database = try store()
        try database.transaction {
            guard let pending = try database.pendingPDFEdits(for: edit.scope.bookID).first, pending.id == edit.id else { return }
            try database.finishPDFEdit(pending)
        }
        try drainClosedFileCleanup()
    }

    func cleanUnqueuedPDFEditFiles() throws {
        let directory = try root().appending(path: ReaderPendingPDFEdit.directory, directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let database = try store()
        try database.transaction {
            let queued = Set(try database.pendingPDFEdits().map(\.id))
            for item in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                if let id = UUID(uuidString: item.lastPathComponent), !queued.contains(id) {
                    try FileManager.default.removeItem(at: item)
                }
            }
        }
    }

    private func pendingPDFEditDirectory(_ id: UUID) throws -> URL {
        try root().appending(path: ReaderPendingPDFEdit.directory, directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func preparePDFEdit(_ edit: ReaderPendingPDFEdit) throws -> ReaderPDFRevision {
        let directory = try pendingPDFEditDirectory(edit.id)
        let output = directory.appending(path: ReaderPendingPDFEdit.outputName)
        if let saved = edit.prepared {
            try Self.checkPDFEditFile(output, identity: saved.file)
            return saved
        }
        try Task.checkCancellation()
        // Recreate any partial output left by an interrupted render.
        if FileManager.default.fileExists(atPath: output.path) { try FileManager.default.removeItem(at: output) }
        let input = directory.appending(path: ReaderPendingPDFEdit.inputName)
        try Self.checkPDFEditFile(input, identity: edit.input)
        let pages: [String]
        guard edit.command.needsInsertedDocument == (edit.inserted != nil) else { throw ReaderFailure.unsupportedPDFEdit }
        if let identity = edit.inserted, case .insert(let anchor) = edit.command {
            let url = directory.appending(path: ReaderPendingPDFEdit.insertedName)
            try Self.checkPDFEditFile(url, identity: identity)
            guard let index = edit.pages.firstIndex(of: anchor), let source = PDFCatalogSource(url: url),
                  source.pageCount > 0, edit.pages.count + source.pageCount <= ReaderPDFRevision.maximumPages
            else { throw ReaderFailure.unsupportedPDFEdit }
            let host = try Data(contentsOf: input)
            let incoming = try Data(contentsOf: url)
            let result: Data
            do { result = try PDFEditingDocument.inserting(incoming, into: host, after: index + 1) }
            catch is CancellationError { throw CancellationError() }
            catch { throw ReaderFailure.unsupportedPDFEdit }
            try result.write(to: output, options: .atomic)
            var ids = edit.pages
            ids.insert(contentsOf: (0..<source.pageCount).map { _ in UUID().uuidString }, at: index + 1)
            pages = ids
        } else if edit.command.hasPreparedSnapshot {
            pages = edit.pages
            try FileManager.default.copyItem(at: input, to: output)
        } else {
            let bytes = try Data(contentsOf: input)
            let result: (pages: [String], data: Data)
            do {
                result = try ReaderPDFEditing.organize(edit.command, pages: edit.pages, editID: edit.id, data: bytes)
            } catch is CancellationError { throw CancellationError() }
            catch { throw ReaderFailure.unsupportedPDFEdit }
            pages = result.pages
            try result.data.write(to: output, options: .atomic)
        }
        let surviving = Set(pages)
        let manifest = (edit.embeddedAnnotations ?? []).filter { surviving.contains($0.pageID) }
        try Self.checkEditableSnapshot(output, pages: pages, command: edit.command, manifest: manifest)
        let (hash, size) = try Self.hashBookFile(output)
        try Self.syncPDFEditFile(output)
        let revision = ReaderPDFRevision(id: edit.id.uuidString, bookID: edit.scope.bookID, parentID: edit.parentID,
                                 file: .init(fingerprint: hash, bytes: size), pages: pages,
                                 createdAt: edit.createdAt,
                                 libraryGeneration: edit.scope.number > 0 ? edit.scope.number : nil,
                                 embeddedAnnotations: manifest.isEmpty ? nil : manifest)
        let data = try JSONEncoder().encode(revision)
        try ReaderCloudMerge.decode(.init(kind: .pdfRevision, id: revision.id, version: revision.id, payload: data))
        return revision
    }

    private static func checkEditableSnapshot(_ url: URL, pages: [String],
                                              command: ReaderPDFEditing.Command? = nil,
                                              manifest: [ReaderPDFEmbeddedAnnotation] = []) throws {
        guard !pages.isEmpty, pages.count <= ReaderPDFRevision.maximumPages,
              pages.allSatisfy(ReaderPDFAnchor.valid), Set(pages).count == pages.count,
              let source = PDFCatalogSource(url: url), source.pageCount == pages.count
        else { throw ReaderFailure.unsupportedPDFEdit }
        let inspection = try source.inspection()
        if !inspection.allowsEditing {
            guard case .saveForm? = command, inspection.calculation != nil else {
                throw ReaderFailure.unsupportedPDFEdit
            }
        }
        guard try verifiesManifest(manifest, pages: pages, source: source) else { throw ReaderFailure.unsupportedPDFEdit }
    }

    private static func installPreparedRevision(from source: URL, to destination: URL) throws {
        do { try FileManager.default.linkItem(at: source, to: destination) }
        catch {
            let stage = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).revision")
            defer { try? FileManager.default.removeItem(at: stage) }
            _ = try copyAndHash(source: source, destination: stage)
            try FileManager.default.moveItem(at: stage, to: destination)
        }
    }

    private static func syncPDFEditFile(_ url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    private static func checkPDFEditFile(_ url: URL, identity: ReaderFileIdentity) throws {
        let (hash, bytes) = try hashBookFile(url)
        guard identity == ReaderFileIdentity(fingerprint: hash, bytes: bytes) else {
            throw ReaderFailure.storage(String(appLocalized: "The pending PDF edit file could not be verified."))
        }
    }

    func choosePDFRevision(_ id: String?, for bookID: String, expected: String?, expectedGeneration: Int = 0) throws {
        let database = try store()
        try database.transaction {
            guard var book = try database.read(.book, id: bookID, as: ReaderBook.self),
                  book.format == .pdf, book.removedAt == nil, book.generation.number == expectedGeneration
            else { throw ReaderFailure.missingBook }
            guard book.pdfRevisionID == expected else { throw ReaderFailure.pdfRevisionChanged }
            if book.pdfRevisionID == id { return }
            if let id {
                guard let revision = try pdfRevision(id, for: bookID), revision.retired != true
                else { throw ReaderFailure.missingBook }
                _ = try file(for: revision)
            }
            book.pdfRevisionID = id
            try database.save(book, kind: .book, id: bookID)
        }
    }

    func cachedPDFRecognition(_ fingerprint: String) throws -> [String: [ReaderPDFRecognizedLine]] {
        let legacyFile = try legacyPDFRecognitionFile(fingerprint)
        let pages = try store().pdfRecognition(fingerprint)
        return pages.isEmpty ? try readLegacyPDFRecognition(legacyFile) : pages
    }

    func cachedPDFRecognition(_ fingerprint: String, profile: ReaderPDFRecognitionProfile, pageID: String? = nil)
        throws -> [String: [ReaderPDFRecognizedLine]] {
        try pdfRecognitionSnapshot(fingerprint, profile: profile, pageID: pageID).pages
    }

    func pdfRecognitionForSummary(_ fingerprint: String, profile: ReaderPDFRecognitionProfile)
        throws -> (pages: [String: [ReaderPDFRecognizedLine]], completed: Set<String>) {
        try pdfRecognitionSnapshot(fingerprint, profile: profile, pageID: nil)
    }

    private func pdfRecognitionSnapshot(_ fingerprint: String, profile: ReaderPDFRecognitionProfile, pageID: String?)
        throws -> (pages: [String: [ReaderPDFRecognizedLine]], completed: Set<String>) {
        guard ReaderCloudMerge.isFingerprint(fingerprint) else { throw ReaderFailure.invalidCloudData }
        let database = try store()
        return try database.transaction {
            var snapshot = try database.pdfRecognitionSnapshot(fingerprint, profile: profile, pageID: pageID)
            guard profile == ReaderPDFRecognition.profile(for: []) else { return snapshot }
            let legacy: [String: [ReaderPDFRecognizedLine]]
            if let pageID {
                guard !snapshot.completed.contains(pageID) else { return snapshot }
                let lines = if try database.hasPDFRecognition(fingerprint) {
                    try database.pdfRecognitionPage(pageID, fingerprint: fingerprint)
                } else {
                    try readLegacyPDFRecognition(legacyPDFRecognitionFile(fingerprint))[pageID] ?? []
                }
                legacy = lines.isEmpty ? [:] : [pageID: lines]
            } else {
                legacy = try cachedPDFRecognition(fingerprint).filter { !snapshot.completed.contains($0.key) }
            }
            snapshot.pages.merge(legacy) { current, old in ReaderPDFRecognition.merge(current, adding: old) }
            return snapshot
        }
    }

    func cachedPDFRecognitionResult(_ key: ReaderPDFRecognitionCacheKey, for generation: ReaderBookGeneration)
        throws -> [ReaderPDFRecognizedLine]? {
        guard try canDownload(generation) else { throw ReaderFailure.missingBook }
        return try store().pdfRecognitionResult(key)
    }

    func savePDFRecognitionResult(_ lines: [ReaderPDFRecognizedLine], key: ReaderPDFRecognitionCacheKey,
                                  for generation: ReaderBookGeneration) throws -> [ReaderPDFRecognizedLine] {
        try Task.checkCancellation()
        guard lines.allSatisfy({ $0.pageID == key.target.pageID }) else { throw ReaderFailure.unsupportedPDFEdit }
        let database = try store()
        return try database.transaction {
            guard try canDownload(generation) else { throw ReaderFailure.missingBook }
            if let existing = try database.pdfRecognitionResult(key) {
                let upgraded = ReaderPDFRecognition.merge(existing, adding: lines, includingNewLines: false)
                if upgraded != existing {
                    try Task.checkCancellation()
                    try database.writePDFRecognitionResult(upgraded, key: key)
                }
                return upgraded
            }
            try migrateLegacyPDFRecognition(key.fingerprint, database: database)
            try Task.checkCancellation()
            var current = lines
            for profile in key.profile.fallbacks {
                let previousKey = ReaderPDFRecognitionCacheKey(fingerprint: key.fingerprint, target: key.target, profile: profile)
                if let previous = try database.pdfRecognitionResult(previousKey) {
                    var retained = Set<UUID>()
                    current = lines.map { line in
                        guard let match = previous.first(where: {
                            !retained.contains($0.id) && $0.text.utf8.elementsEqual(line.text.utf8)
                                && ReaderPDFRecognition.sameLine($0, line)
                        }) else { return line }
                        retained.insert(match.id)
                        var line = line
                        line.id = match.id
                        return line
                    }
                    break
                }
            }
            try Task.checkCancellation()
            try database.writePDFRecognitionResult(current, key: key)
            return current
        }
    }

    func correctPDFRecognitionLine(_ original: ReaderPDFRecognizedLine, text: String, key: ReaderPDFRecognitionCacheKey,
                                   for generation: ReaderBookGeneration) throws -> [ReaderPDFRecognizedLine] {
        guard original.pageID == key.target.pageID, let updated = original.correcting(text)
        else { throw ReaderFailure.unsupportedPDFEdit }
        let database = try store()
        return try database.transaction {
            guard try canDownload(generation) else { throw ReaderFailure.missingBook }
            guard var lines = try database.pdfRecognitionResult(key),
                  let index = lines.firstIndex(where: { $0.id == original.id }), lines[index] == original
            else { throw ReaderFailure.pdfRevisionChanged }
            if updated != original {
                lines[index] = updated
                try database.writePDFRecognitionResult(lines, key: key)
            }
            return lines
        }
    }

    func savePDFRecognitionPage(_ lines: [ReaderPDFRecognizedLine], pageID: String, fingerprint: String,
                                for generation: ReaderBookGeneration) throws -> [ReaderPDFRecognizedLine] {
        try Task.checkCancellation()
        guard !lines.isEmpty, lines.allSatisfy({ $0.pageID == pageID }) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let database = try store()
        return try autoreleasepool {
            try database.transaction {
                guard try canDownload(generation) else { throw ReaderFailure.missingBook }
                try migrateLegacyPDFRecognition(fingerprint, database: database)
                let cached = try database.pdfRecognitionPage(pageID, fingerprint: fingerprint)
                let merged = ReaderPDFRecognition.merge(cached, adding: lines)
                try Task.checkCancellation()
                if merged != cached {
                    try database.writePDFRecognitionPage(merged, pageID: pageID, fingerprint: fingerprint)
                }
                return merged
            }
        }
    }

    private func migrateLegacyPDFRecognition(_ fingerprint: String, database: ReaderDatabase) throws {
        let legacyFile = try legacyPDFRecognitionFile(fingerprint)
        guard FileManager.default.fileExists(atPath: legacyFile.path),
              try !database.hasPDFRecognition(fingerprint) else { return }
        for (key, page) in try readLegacyPDFRecognition(legacyFile) {
            try Task.checkCancellation()
            try database.writePDFRecognitionPage(page, pageID: key, fingerprint: fingerprint)
        }
    }

    private func legacyPDFRecognitionFile(_ fingerprint: String) throws -> URL {
        guard ReaderCloudMerge.isFingerprint(fingerprint) else { throw ReaderFailure.invalidCloudData }
        return try root().appending(path: "PDF Recognition/\(fingerprint).json")
    }

    private func readLegacyPDFRecognition(_ file: URL) throws -> [String: [ReaderPDFRecognizedLine]] {
        do {
            let lines = try JSONDecoder().decode([ReaderPDFRecognizedLine].self, from: Data(contentsOf: file))
            return Dictionary(grouping: lines, by: \.pageID)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    private static func matchesRevisionPDF(_ file: URL, revision: ReaderPDFRevision) throws -> Bool {
        guard let source = PDFCatalogSource(url: file), !source.isEncrypted, !source.isLocked,
              source.pageCount == revision.pages.count else { return false }
        return try verifiesManifest(revision.embeddedAnnotations ?? [], pages: revision.pages, source: source)
    }

    private static func verifiesManifest(_ manifest: [ReaderPDFEmbeddedAnnotation], pages: [String],
                                         source: PDFCatalogSource) throws -> Bool {
        guard !manifest.isEmpty else { return true }
        let order = ReaderPDFPageOrder(pages)
        guard ReaderPDFEmbeddedAnnotation.valid(manifest, on: order) else { return false }
        var pagesByName = [String: Int]()
        for entry in manifest {
            guard let index = order.indices[entry.pageID] else { return false }
            pagesByName[entry.name] = index + 1
        }
        return try source.verifiesSnapshot(pagesByName)
    }

    private static func validateRevisionPDF(_ stage: URL, revision: ReaderPDFRevision) throws {
        guard try matchesRevisionPDF(stage, revision: revision) else { throw ReaderFailure.invalidCloudData }
    }

    func installCloudRevision(_ source: URL, for revision: ReaderPDFRevision) throws -> URL {
        try Task.checkCancellation()
        guard try canDownload(.init(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)),
              try pdfRevision(revision.id, for: revision.bookID) == revision else { throw ReaderFailure.missingBook }
        let target = try revisionFile(for: revision.file)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let stage = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (hash, size) = try Self.copyAndHash(source: source, destination: stage)
        guard hash == revision.file.fingerprint, size == revision.file.bytes else { throw ReaderFailure.invalidCloudData }
        try Self.validateRevisionPDF(stage, revision: revision)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: stage, to: target)
        return target
    }

    private func revisionDirectory() throws -> URL {
        let folder = try root().appending(path: "PDF Revisions", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func revisionFile(for file: ReaderFileIdentity) throws -> URL {
        guard file.isValid else { throw ReaderFailure.invalidCloudData }
        return try revisionDirectory().appending(path: "\(file.fingerprint).pdf")
    }

    func installCloudFile(_ source: URL, for book: ReaderBook) throws -> URL {
        try Task.checkCancellation()
        guard book.generation.isValid else { throw ReaderFailure.invalidCloudData }
        guard try canDownload(book.generation) else { throw ReaderFailure.missingBook }
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let target = Self.fileURL(book, in: directory)
        if FileManager.default.fileExists(atPath: target.path) {
            if book.format == .pdf && book.coverPreview != nil && Self.isEncryptedPDF(at: target) {
                try confirmCloudOriginal(book.generation, encryptedPDF: true)
            }
            return target
        }
        let stage = directory.appending(path: ".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (hash, size) = try Self.copyAndHash(source: source, destination: stage)
        guard hash == book.id, size == book.bytes, try Self.detectFormat(stage, size: size) == book.format else {
            throw ReaderFailure.invalidCloudData
        }
        try Task.checkCancellation()
        try confirmCloudOriginal(book.generation, encryptedPDF: book.format == .pdf && Self.isEncryptedPDF(at: stage))
        try FileManager.default.moveItem(at: stage, to: target)
        return target
    }

    enum OfflineFile: Sendable {
        case original(ReaderBook)
        case pdf(ReaderPDFRevision)
        case epub(ReaderDerivedEPUB)
    }

    func mergePDFs(_ scopes: [ReaderBookGeneration],
                   download: @Sendable (OfflineFile) async throws -> Void) async throws -> Data {
        guard scopes.count >= 2, Set(scopes).count == scopes.count else { throw ReaderFailure.unsupportedPDFEdit }
        let partition = partitionRevision
        let selected = try scopes.map { try offlineBook($0, partition: partition) }
        guard selected.allSatisfy({ $0.format == .pdf }) else { throw ReaderFailure.unsupportedPDFEdit }
        let leases = try scopes.map { try acquireReadingLease(for: $0) }
        defer { withExtendedLifetime(leases) {} }

        for book in selected {
            let source = try selectedOfflineRevision(of: book) ?? .original(book)
            try await ensureOfflineFile(source, download: download)
        }

        func confirmSelection(_ book: ReaderBook) throws -> ReaderBook {
            let current = try offlineBook(book.generation, partition: partition)
            guard current.pdfRevisionID == book.pdfRevisionID else { throw ReaderFailure.pdfRevisionChanged }
            return current
        }
        let database = try store()
        var total = 0
        let copies = try database.transaction {
            try selected.map { book -> (title: String, data: Data) in
                try Task.checkCancellation()
                let current = try confirmSelection(book)
                let revision: ReaderPDFRevision?
                if let id = current.pdfRevisionID {
                    guard let item = try pdfRevision(id, for: book.id) else { throw ReaderFailure.cloudFileNotReady }
                    revision = item
                } else {
                    revision = nil
                }
                let url = try revision.map { try file(for: $0) } ?? file(for: current)
                guard let source = PDFCatalogSource(url: url), source.pageCount > 0,
                      source.pageCount <= ReaderPDFRevision.maximumPages - total else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                let pages = revision?.pages ?? ReaderPDFAnchor.originalPages(count: source.pageCount)
                let fallback = revision?.embeddedAnnotations ?? []
                try Self.checkEditableSnapshot(url, pages: pages, manifest: fallback)
                let original = revision == nil && current.nativePDFAnnotationVersion == ReaderPDFAnnotations.originalVersion
                    && current.nativePDFDrawingAnnotationsAdopted == true && current.nativePDFInkGeometryAdopted == true
                    && current.nativePDFShapeGeometryAdopted == true
                guard let snapshot = try snapshotPDFMarks(at: url, order: ReaderPDFPageOrder(pages), scope: current.generation,
                                                          fallback: fallback, database: database, originalInput: original)
                else { throw ReaderFailure.unsupportedPDFEdit }
                total += pages.count
                return (book.title, try snapshot.bytes ?? Data(contentsOf: url, options: .mappedIfSafe))
            }
        }
        let data: Data
        do { data = try PDFEditingDocument.merging(copies) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ReaderFailure.unsupportedPDFEdit }
        for book in selected { _ = try confirmSelection(book) }
        return data
    }

    func prepareOfflineReading(_ scope: ReaderBookGeneration,
                               download: @Sendable (OfflineFile) async throws -> Void) async throws {
        let partition = partitionRevision
        let lease = try acquireReadingLease(for: scope)
        defer { withExtendedLifetime(lease) {} }
        let book = try offlineBook(scope, partition: partition)
        try await ensureOfflineFile(.original(book), download: download)

        while true {
            let selected = try offlineBook(scope, partition: partition)
            let revision = try selectedOfflineRevision(of: selected)
            do {
                if let revision { try await ensureOfflineFile(revision, download: download) }
            } catch {
                let current = try offlineBook(scope, partition: partition)
                if current.pdfRevisionID != selected.pdfRevisionID || current.epubRevisionID != selected.epubRevisionID {
                    continue
                }
                throw error
            }
            let current = try offlineBook(scope, partition: partition)
            if current.pdfRevisionID == selected.pdfRevisionID && current.epubRevisionID == selected.epubRevisionID {
                _ = try file(for: current)
                return
            }
        }
    }

    struct PreparedPDFReadingRevision: Sendable {
        let book: ReaderBook
        let revision: ReaderPDFRevision?
        let file: URL
        var repairIssue: String? = nil
    }

    func preparePDFReadingRevision(_ id: String?, for scope: ReaderBookGeneration,
                                   originalForRepair: URL? = nil,
                                   obtain: @Sendable (ReaderPDFRevision) async throws -> Void) async throws
        -> PreparedPDFReadingRevision? {
        let partition = partitionRevision
        let selected = try offlineBook(scope, partition: partition)
        guard selected.format == .pdf, selected.pdfRevisionID == id else { return nil }
        var source: PreparedPDFReadingRevision
        if let id {
            guard let revision = try pdfRevision(id, for: scope.bookID) else { throw ReaderFailure.cloudFileNotReady }
            do {
                try await obtain(revision)
            } catch {
                guard try offlineBook(scope, partition: partition).pdfRevisionID == id else { return nil }
                throw error
            }
            let current = try offlineBook(scope, partition: partition)
            guard current.pdfRevisionID == id else { return nil }
            source = .init(book: current, revision: revision, file: try file(for: revision))
        } else {
            source = .init(book: selected, revision: nil, file: try originalForRepair ?? file(for: selected))
        }
        guard originalForRepair != nil else { return source }
        do {
            return try await repairPDFFontLengths(source, partition: partition) ?? source
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard try offlineBook(scope, partition: partition).pdfRevisionID == id else { return nil }
            source.repairIssue = error.localizedDescription
            return source
        }
    }

    private func repairPDFFontLengths(_ source: PreparedPDFReadingRevision, partition: UUID) async throws
        -> PreparedPDFReadingRevision? {
        let scope = source.book.generation
        let parent = source.revision?.id
        guard !source.book.requiresPassword, source.book.pdfEncrypted != true, source.revision?.retired != true,
              try pdfWriteback(source.book) == nil,
              try !store().pendingPDFEdits(for: scope.bookID).contains(where: { $0.scope == scope }) else { return nil }
        let identity = source.revision?.file ?? ReaderFileIdentity(source.book)
        guard let repair = try await Self.readPDFFontRepair(from: source.file, expected: identity) else { return nil }
        let current = try offlineBook(scope, partition: partition)
        guard current.pdfRevisionID == parent else { throw ReaderFailure.pdfRevisionChanged }
        guard try pdfWriteback(current) == nil,
              try !store().pendingPDFEdits(for: scope.bookID).contains(where: { $0.scope == scope }) else { return nil }

        let repairedFile = Self.pdfIdentity(repair.data)
        let pages = source.revision?.pages ?? ReaderPDFAnchor.originalPages(count: repair.pageCount)
        let revision: ReaderPDFRevision
        if let existing = try pdfRevisions(for: scope.bookID).first(where: {
            $0.parentID == parent && $0.file == repairedFile && $0.pages == pages
        }), (try? file(for: existing)) != nil {
            try choosePDFRevision(existing.id, for: scope.bookID, expected: parent, expectedGeneration: scope.number)
            revision = existing
        } else {
            let stage = try revisionDirectory().appending(path: ".\(UUID().uuidString).font-repair")
            defer { try? FileManager.default.removeItem(at: stage) }
            try repair.data.write(to: stage, options: .atomic)
            revision = try savePDFRevision(from: stage, bookID: scope.bookID, expectedParent: parent, pages: pages,
                                           expectedGeneration: scope.number, expectedFile: repairedFile,
                                           repairAnnotations: source.revision?.embeddedAnnotations ?? [])
        }
        return .init(book: try offlineBook(scope, partition: partition), revision: revision, file: try file(for: revision))
    }

    @concurrent
    private static func readPDFFontRepair(from url: URL, expected: ReaderFileIdentity) async throws
        -> (data: Data, pageCount: Int)? {
        guard expected.bytes < 1 << 30,
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe), bytes.count == expected.bytes else { return nil }
        let repair: (data: Data, pageCount: Int)?
        do { repair = try PDFEditingDocument.repairingFontLengths(bytes) }
        catch is CancellationError { throw CancellationError() }
        catch { return nil }
        guard let repair else { return nil }
        try Task.checkCancellation()
        guard pdfIdentity(bytes) == expected else { throw ReaderBookFolder.Failure.fileChanged }
        return repair
    }

    private func offlineBook(_ scope: ReaderBookGeneration, partition: UUID) throws -> ReaderBook {
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard let book = try store().read(.book, id: scope.bookID, as: ReaderBook.self),
              book.generation == scope, book.removedAt == nil else { throw ReaderFailure.missingBook }
        return book
    }

    private func selectedOfflineRevision(of book: ReaderBook) throws -> OfflineFile? {
        if let id = book.pdfRevisionID {
            guard let revision = try pdfRevision(id, for: book.id) else { throw ReaderFailure.cloudFileNotReady }
            return .pdf(revision)
        }
        if let id = book.epubRevisionID {
            guard let edition = try derivedEPUB(id, for: book.generation) else { throw ReaderFailure.cloudFileNotReady }
            return .epub(edition)
        }
        return nil
    }

    private func ensureOfflineFile(_ request: OfflineFile,
                                   download: @Sendable (OfflineFile) async throws -> Void) async throws {
        func checkFile() throws {
            switch request {
            case .original(let book): _ = try file(for: book)
            case .pdf(let revision): _ = try file(for: revision)
            case .epub(let edition): _ = try file(for: edition)
            }
        }
        do { try checkFile() }
        catch ReaderFailure.missingBook {
            try await download(request)
            try Task.checkCancellation()
            try checkFile()
        }
    }

    func removeDownloadedFile(_ book: ReaderBook) throws {
        let database = try store()
        let root = try root().standardizedFileURL
        let files = FileManager.default
        try ReaderReadingLease.withOpenBooks(in: root) { readers in
            guard !readers.contains(book.generation) else { throw ReaderFailure.bookOpenForReading }
            try database.transaction {
                guard let current = try database.read(.book, id: book.id, as: ReaderBook.self),
                      current.generation == book.generation, current.removedAt == nil
                else { throw ReaderFailure.missingBook }
                guard try database.canEvictBook(current.id) else { throw ReaderFailure.cloudFileNotReady }
                guard try database.pendingPDFEdits(for: book.id).isEmpty else { throw ReaderFailure.pdfEditPending }

                let revisions = try database.readingFileRevisions()
                let shared = Set(revisions.lazy.filter { $0.scope != book.generation }.map {
                    Self.localRevisionURL($0, in: root)
                })
                var targets = Set<URL>()
                for revision in revisions where revision.scope == book.generation {
                    let url = Self.localRevisionURL(revision, in: root)
                    guard !shared.contains(url), files.fileExists(atPath: url.path) else { continue }
                    if revision.kind == .epubRevision,
                       try database.read(.epubRevision, id: revision.id, as: ReaderDerivedEPUB.self)?.folderBacked == true {
                        continue
                    }
                    if revision.kind == .pdfRevision,
                       try database.read(.pdfRevision, id: revision.id, as: ReaderPDFRevision.self)?.folderBacked == true {
                        continue
                    }
                    guard try database.cloudSystemFields(kind: revision.kind, id: revision.id)?.isEmpty == false
                    else { throw ReaderFailure.cloudFileNotReady }
                    targets.insert(url)
                }
                let original = Self.fileURL(current, in: root.appending(path: "Books", directoryHint: .isDirectory))
                // The written PDF is a user document, not a replaceable download.
                if try pdfWriteback(current) != nil { throw ReaderFailure.cloudFileNotReady }
                let checkpoint = ReaderCloudDownloadCache.bookDirectory(in: root, scope: book.generation)
                for url in Array(targets) + [original, checkpoint] {
                    do { try files.removeItem(at: url) }
                    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
                }
            }
        }
    }

    private static func localRevisionURL(_ revision: ReaderDatabase.ReadingFileRevision, in root: URL) -> URL {
        let pdf = revision.kind == .pdfRevision
        let folder = pdf ? "PDF Revisions" : ReaderDerivedEPUB.directory
        return root.appending(path: folder, directoryHint: .isDirectory)
            .appending(path: revision.fingerprint).appendingPathExtension(pdf ? "pdf" : "epub")
    }

    func pendingCloudChanges(limit: Int = 100, batch: ReaderCloudChangeBatch = .all) throws -> [ReaderPendingChange] {
        try store().pendingChanges(limit: limit, batch: batch)
    }

    func stageOriginalUploadBeforePublishing(_ change: ReaderPendingChange, for book: ReaderBook) throws {
        let database = try store()
        try database.transaction {
            guard change.kind == .book, change.id == book.id,
                  let upload = try database.cloudUpload(for: change), upload.systemFields?.isEmpty != false,
                  var current = try database.read(.book, id: book.id, as: ReaderBook.self),
                  current.generation == book.generation, current.originalFileUploaded != false else { return }
            _ = try managedFileForCloudUpload(current)
            current.originalFileUploaded = false
            try database.save(current, kind: .book, id: current.id)
        }
    }

    func pendingCloudOriginalUploads(limit: Int = 2) throws -> [ReaderBook] {
        try Array(localOriginalUploads(includeUnpublished: false).prefix(limit))
    }

    private func localOriginalUploads(includeUnpublished: Bool) throws -> [ReaderBook] {
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        return try store().booksAwaitingOriginalUpload(includeUnpublished: includeUnpublished).filter {
            $0.removedAt == nil && FileManager.default.isReadableFile(atPath: Self.fileURL($0, in: directory).path)
        }
    }

    func cloudProgress() throws -> ReaderCloudProgress {
        try Task.checkCancellation()
        let database = try store()
        let counts = try database.cloudQueueCounts()
        let originals = try localOriginalUploads(includeUnpublished: true)
        return try ReaderCloudProgress(pendingRecords: counts.records, pendingFiles: counts.files + originals.count,
                                       cleanupPending: counts.cleanup, lastSuccess: database.lastSuccessfulCloudSync())
    }

    func cloudRecordSummaries(stage: ReaderCloudRecordStage, search: String, offset: Int, limit: Int)
        throws -> [ReaderCloudRecordSummary] {
        try Task.checkCancellation()
        return try store().cloudRecordSummaries(stage: stage, search: search, offset: offset, limit: limit)
    }

    func finishCloudSyncIfDrained(at date: Date = Date()) throws -> Bool {
        try Task.checkCancellation()
        let database = try store()
        return try database.transaction {
            let counts = try database.cloudQueueCounts()
            guard counts.records == 0, counts.files == 0, !counts.cleanup,
                  try localOriginalUploads(includeUnpublished: false).isEmpty else { return false }
            try Task.checkCancellation()
            try database.saveSuccessfulCloudSync(at: date)
            return true
        }
    }

    func confirmCloudOriginal(_ scope: ReaderBookGeneration, encryptedPDF: Bool = false) throws {
        let database = try store()
        try database.transaction {
            guard var book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, try !database.isClosed(scope) else { return }
            let original = book
            if book.originalFileUploaded == false { book.originalFileUploaded = true }
            if encryptedPDF && book.format == .pdf { book.recordPDFEncryption() }
            if book != original { try database.save(book, kind: .book, id: book.id) }
        }
    }

    func pendingCloudAssetCleanup(limit: Int = 4) throws -> [ReaderBookGeneration] {
        try store().pendingCloudAssetCleanup(limit: limit)
    }

    func finishCloudAssetCleanup(_ scope: ReaderBookGeneration) throws {
        try store().finishCloudAssetCleanup(scope)
    }

    func queueLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset) throws -> Bool {
        let database = try store()
        return try database.transaction { try database.queueLegacyCloudAsset(asset) }
    }

    func pendingLegacyCloudAssets(limit: Int) throws -> [ReaderLegacyCloudAsset] {
        try store().pendingLegacyCloudAssets(limit: limit)
    }

    func canMigrateLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset) throws -> Bool {
        try store().canMigrateLegacyCloudAsset(asset)
    }

    func finishLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset) throws {
        try store().finishLegacyCloudAsset(asset)
    }

    func nextLegacyCloudAssetAttempt() throws -> Date? {
        try store().nextLegacyCloudAssetAttempt()
    }

    func deferLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset, until date: Date) throws {
        try store().deferLegacyCloudAsset(asset, until: date)
    }

    func cloudSystemFields(for change: ReaderPendingChange) throws -> Data? {
        try store().cloudSystemFields(kind: change.kind, id: change.id)
    }

    func isEPUBRevisionOnCloud(_ id: String) throws -> Bool {
        try store().cloudSystemFields(kind: .epubRevision, id: id)?.isEmpty == false
    }

    func isPDFRevisionOnCloud(_ id: String) throws -> Bool {
        try store().cloudSystemFields(kind: .pdfRevision, id: id)?.isEmpty == false
    }

    func cloudUpload(for change: ReaderPendingChange) throws -> ReaderCloudUpload? {
        try store().cloudUpload(for: change)
    }

    func prepareCloudUpload(for change: ReaderPendingChange) throws -> ReaderCloudUpload? {
        try store().prepareCloudUpload(for: change)
    }

    func acknowledgeCloudChange(_ change: ReaderPendingChange, systemFields: Data) throws {
        try store().acknowledge(change, systemFields: systemFields)
    }

    func stageCloudChanges(_ records: [ReaderRemoteRecord]) throws {
        try store().stageRemote(records)
    }

    func cloudCheckpoint(_ account: String) throws -> Data? {
        try store().checkpoint(for: account)
    }

    // A missing or unreadable cursor requests a replay. Keep the queues and replace
    // the stored cursor only when the next successful fetch or engine update commits.
    func cloudCatalogCursor(_ key: String) throws -> CKServerChangeToken? {
        guard let data = try cloudCheckpoint(key) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data)
    }

    func cloudEngineState(_ key: String) throws -> CKSyncEngine.State.Serialization? {
        guard let data = try cloudCheckpoint(key) else { return nil }
        return try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: data)
    }

    func advanceCloudCheckpoint(_ account: String, to data: Data) throws -> Bool {
        try store().advanceCloudCheckpoint(account: account, checkpoint: data)
    }

    func applyCloudCatalogPage(_ records: [ReaderRemoteRecord], account: String, checkpoint: Data) throws -> Bool {
        let database = try store()
        try database.stageRemote(records)
        return try database.advanceCloudCheckpoint(account: account, checkpoint: checkpoint)
    }

    func saveCloudEngineCheckpoint(_ account: String, to data: Data) throws {
        try store().applyRemoteBatch(account: account, checkpoint: data) {}
    }

    func resetCloudCheckpoint(_ account: String, discardInbox: Bool = true) throws {
        try store().resetCloudCheckpoint(account: account, discardInbox: discardInbox)
    }

    func resolveCloudConflict(_ item: ReaderRemoteRecord) throws {
        try store().resolveServerConflict(item)
    }

    private func canDownload(_ generation: ReaderBookGeneration) throws -> Bool {
        guard let book = try store().read(.book, id: generation.bookID, as: ReaderBook.self) else { return false }
        return book.generation == generation && book.removedAt == nil
    }

    func updateMetadata(_ bookID: String, title: String, author: String, expectedGeneration: Int? = nil) throws {
        try changeBook(bookID, expectedGeneration: expectedGeneration) {
            if !title.isEmpty { $0.title = title }
            $0.author = author
            $0.metadataEdited = true
        }
    }

    func updatePublicationPreview(_ bookID: String, metadata: ReaderPublicationMetadata,
                                  expectedGeneration: Int = 0) throws {
        try changeBook(bookID, expectedGeneration: expectedGeneration) {
            $0.applyPublicationMetadata(metadata)
        }
    }

    func setStatus(_ status: ReaderStatus, for bookID: String, expectedGeneration: Int? = nil) throws {
        try changeBook(bookID, expectedGeneration: expectedGeneration) { try $0.markStatus(status) }
    }

    func setStatus(_ status: ReaderStatus, for books: [ReaderBookGeneration], scope: UUID) throws {
        let database = try knowledgeDatabase(scope)
        try database.transaction {
            for generation in books {
                let id = generation.bookID
                guard var book = try database.read(.book, id: id, as: ReaderBook.self),
                      book.generation == generation, book.removedAt == nil else { throw ReaderFailure.missingBook }
                guard book.status != status else { continue }
                try book.markStatus(status)
                try database.save(book, kind: .book, id: id)
            }
        }
    }

    func setRemoved(_ removed: Bool, for bookID: String) throws {
        try setRemoved(removed, for: [bookID])
    }

    @discardableResult
    func moveToTrash(_ books: Set<ReaderBookGeneration>) throws -> Set<String> {
        try setRemoved(true, for: Set(books.map(\.bookID)), expected: books)
    }

    @discardableResult
    func restoreFromTrash(_ books: Set<ReaderBookGeneration>) throws -> Set<String> {
        try setRemoved(false, for: Set(books.map(\.bookID)), expected: books)
    }

    func setRemoved(_ removed: Bool, for bookIDs: Set<String>) throws {
        _ = try setRemoved(removed, for: bookIDs, expected: nil)
    }

    private func setRemoved(_ removed: Bool, for bookIDs: Set<String>,
                            expected: Set<ReaderBookGeneration>?) throws -> Set<String> {
        let database = try store()
        let date = removed ? Date() : nil
        var changed = Set<String>()
        try database.transaction {
            for id in bookIDs.sorted() {
                guard var book = try database.read(.book, id: id, as: ReaderBook.self),
                      expected?.contains(book.generation) ?? true,
                      (book.removedAt != nil) != removed else { continue }
                book.removedAt = date
                try database.save(book, kind: .book, id: id)
                changed.insert(id)
            }
        }
        return changed
    }

    func closeDeletedBook(_ generation: ReaderBookGeneration) throws {
        try closeDeletedBooks([generation])
    }

    func permanentlyDeleteBooks(_ generations: Set<ReaderBookGeneration>) throws -> String? {
        try closeDeletedBooks(generations)
        // Move the files before another book operation can occupy the library actor.
        // A provider failure leaves its receipt pending, while the closure can sync.
        do { try drainClosedFileCleanup(); return nil }
        catch is CancellationError { return nil }
        catch { return error.localizedDescription }
    }

    func closeDeletedBooks(_ generations: Set<ReaderBookGeneration>) throws {
        let database = try store()
        var history: [ReaderBookGeneration: [LegacyRevision]]?
        try database.closeDeletedBooks(generations) { book in
            guard let key = try database.bookFolderPath(for: book.generation),
                  let original = try? ReaderBookFolder.Reference(key: key),
                  try isHomeBook(original) else { return [] }
            if history == nil { history = try legacyRevisions() }
            return try bookTrashFiles(book, original: original, revisions: history?[book.generation] ?? [])
        }
    }

    func drainClosedFileCleanup() throws {
        let libraryRoot = try root().standardizedFileURL
        try ReaderReadingLease.cleanClosedFiles(in: libraryRoot) { readers in
            let database = try store()
            try database.drainClosedFiles(protecting: readers, trash: trashClosedBookFile) { file in
                let folder = libraryRoot.appending(path: file.directory, directoryHint: .isDirectory)
                let url = folder.appending(path: file.filename)
                var targets = [url]
                if file.kind == .original {
                    targets.append(ReaderCloudDownloadCache.bookDirectory(
                        in: libraryRoot, originalStem: url.deletingPathExtension().lastPathComponent))
                }
                for target in targets {
                    do { try FileManager.default.removeItem(at: target) }
                    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
                }
            }
        }
    }

    func resumeClosedFileCleanup() async throws -> Bool {
        guard !resumingClosedFiles else { return false }
        guard try store().hasPendingClosedFiles() else { return true }
        resumingClosedFiles = true
        defer { resumingClosedFiles = false }
        let cleanup = ReaderLibrary(root: try root())
        try await cleanup.drainClosedFileCleanup()
        return try !store().hasPendingClosedFiles()
    }

    private func bookTrashFiles(_ book: ReaderBook, original: ReaderBookFolder.Reference,
                                revisions: [LegacyRevision]) throws -> [ReaderBookTrashFile] {
        let libraryRoot = try root()
        var files: [ReaderBookTrashFile] = []
        func addManaged(_ kind: ReaderClosedFile.Kind, _ filename: String, _ identity: ReaderFileIdentity) {
            let file = ReaderClosedFile(kind: kind, filename: filename, fingerprint: identity.fingerprint)
            let stamp = try? FileStamp(ReaderBookFolder.file("\(file.directory)/\(filename)", in: libraryRoot))
            files.append(.init(scope: book.generation, location: .managed(file), identity: identity, stamp: stamp,
                               authorizedFolder: nil))
        }
        func addLinked(_ reference: ReaderBookFolder.Reference, _ identity: ReaderFileIdentity) {
            guard let folder = try? linkedBookFolder(reference.location),
                  let url = try? folder.file(reference.path), let stamp = try? FileStamp(url) else { return }
            let digest = Data(SHA256.hash(data: folder.bookmark))
            files.append(.init(scope: book.generation, location: .linked(key: reference.key, bookmarkDigest: digest),
                               identity: identity, stamp: stamp,
                               authorizedFolder: folder.access.url.resolvingSymlinksInPath().path))
        }

        let originalFile = ReaderFileIdentity(book)
        let writeback = try? pdfWriteback(book)
        addLinked(original, writeback?.output ?? originalFile)
        addManaged(.original, "\(book.generation.originalFilenameStem).\(book.format.rawValue)", originalFile)
        for revision in revisions {
            try Task.checkCancellation()
            let kind: ReaderClosedFile.Kind = revision.format == .pdf ? .revision : .derivedEPUB
            addManaged(kind, "\(revision.identity.fingerprint).\(revision.format.rawValue)", revision.identity)
            if let reference = try revisionReference(revision.id, scope: book.generation),
               reference.path.hasPrefix(ReaderBookFolder.revisionFolder + "/") {
                addLinked(reference, revision.identity)
            }
        }
        return files
    }

    private func trashClosedBookFile(_ file: ReaderBookTrashFile) throws {
        guard let stamp = file.stamp else { return }
        let url: URL
        let access: ReaderImportSource?
        switch file.location {
        case .managed(let managed):
            url = try ReaderBookFolder.file("\(managed.directory)/\(managed.filename)", in: root())
            access = nil
        case .linked(let key, let bookmarkDigest):
            let database = try store()
            if let owner = try database.bookFolderOwners()[key], try !database.isClosed(owner) { return }
            let reference = try ReaderBookFolder.Reference(key: key)
            if try database.hasRevisionFileBinding(reference) { return }
            #if os(iOS)
            if reference.location == ReaderBookFolder.home, let previous = file.authorizedFolder,
               Self.isAppDocumentsPath(previous),
               let bookmark = try database.bookFolderBookmark(reference.location),
               Data(SHA256.hash(data: bookmark)) == bookmarkDigest,
               let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                // An app update can relocate Documents without changing its bookmark or the underlying file.
                url = try ReaderBookFolder.file(reference.path, in: documents)
                access = ReaderImportSource(documents)
                break
            }
            #endif
            guard let folder = try linkedBookFolder(reference.location) else { throw ReaderBookFolder.Failure.unavailable }
            let root = folder.access.url.resolvingSymlinksInPath().path
            let sameBookmark = Data(SHA256.hash(data: folder.bookmark)) == bookmarkDigest
            guard file.authorizedFolder.map({ $0 == root }) ?? sameBookmark
            else { throw ReaderBookFolder.Failure.unavailable }
            url = try folder.file(reference.path)
            access = folder.access
        }
        defer { withExtendedLifetime(access) {} }
        var info = stat()
        if lstat(url.path, &info) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if code == .ENOENT { return }
            throw POSIXError(code)
        }
        guard !ReaderBookFolder.placeholder(url) else { throw ReaderBookFolder.Failure.fileUnavailable }
        let current = try FileStamp(url)
        let original = stamp.identity
        // A file provider can update timestamps without replacing the file. The
        // native move still verifies its full contents against the catalog identity.
        guard current.identity.device == original.device, current.identity.inode == original.inode,
              current.identity.created == original.created, current.identity.nanos == original.nanos else { return }
        do { try trashVerifiedBookFile(url, identity: file.identity, expectedStamp: current) }
        catch ReaderBookFolder.Failure.fileChanged { return }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // The missing path can be the provider's trash destination. Retry if the source is still present.
            if lstat(url.path, &info) != 0 && errno == ENOENT { return }
            throw error
        }
    }

    #if os(iOS)
    private static func isAppDocumentsPath(_ path: String) -> Bool {
        let parts = URL(fileURLWithPath: path).pathComponents
        return parts.count >= 6 && Array(parts.suffix(5).prefix(3)) == ["Containers", "Data", "Application"] &&
            UUID(uuidString: parts[parts.count - 2]) != nil && parts.last == "Documents"
    }
    #endif

    func recoveredNotes() throws -> [ReaderRecoveredNote] {
        try store().recoveredMarks().map(ReaderRecoveredNote.init)
    }

    func restoreRecoveredNote(_ note: ReaderRecoveredNote, into generation: ReaderBookGeneration) throws {
        let database = try store()
        try database.transaction {
            guard generation.bookID == note.scope.bookID, generation.number > note.scope.number,
                  let book = try database.read(.book, id: generation.bookID, as: ReaderBook.self),
                  book.generation == generation, book.removedAt == nil,
                  let payload = try database.recoveredMarkPayload(note)
            else { throw ReaderFailure.missingBook }
            guard var fields = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
            else { throw ReaderFailure.invalidCloudData }
            switch note.kind {
            case .pdfMark:
                guard book.format == .pdf, let anchor = fields["pageID"] as? String else {
                    throw ReaderFailure.recoveredNoteLocationUnavailable
                }
                let pages: [String]
                if let revisionID = book.pdfRevisionID {
                    guard let revision = try pdfRevision(revisionID, for: book.id) else {
                        throw ReaderFailure.recoveredNoteLocationUnavailable
                    }
                    pages = revision.pages
                } else {
                    guard let document = try? PDFCatalogSource(url: file(for: book)), !document.isLocked else {
                        throw ReaderFailure.recoveredNoteLocationUnavailable
                    }
                    pages = ReaderPDFAnchor.originalPages(count: document.pageCount)
                }
                guard let position = pages.firstIndex(of: anchor) else {
                    throw ReaderFailure.recoveredNoteLocationUnavailable
                }
                fields["pageIndex"] = position
                fields.removeValue(forKey: "nativeOriginID")
            case .textMark:
                guard book.format != .pdf else { throw ReaderFailure.recoveredNoteLocationUnavailable }
            default:
                throw ReaderFailure.invalidCloudData
            }
            let id = UUID().uuidString
            fields["id"] = id
            fields["libraryGeneration"] = generation.number
            let restored = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
            try ReaderCloudMerge.decode(.init(kind: note.kind, id: id, version: id, payload: restored))
            try database.savePayload(restored, kind: note.kind, id: id)
            try database.removeRecoveredMark(note)
        }
    }

    @discardableResult
    func savePosition(_ location: ReaderLocation, for bookID: String, reachedEnd: Bool,
                      expectedGeneration: Int = 0, from visibleBasis: ReaderPositionBasis? = nil,
                      observingStatus observation: ReaderStatusObservation? = nil,
                      readingEditionID: String? = nil)
        throws -> ReaderPositionCandidate? {
        try Task.checkCancellation()
        let database = try store()
        return try database.transaction {
            guard var book = try database.read(.book, id: bookID, as: ReaderBook.self),
                  book.removedAt == nil, book.generation.number == expectedGeneration else { return nil }
            if book.format == .mobi, let fingerprint = location.publicationRevision, fingerprint != book.id {
                return nil
            }
            if book.format == .azw3, let fingerprint = location.publicationRevision {
                let editionID = readingEditionID ?? book.epubRevisionID ?? book.id
                if editionID != book.id {
                    guard try derivedEPUB(editionID, for: book.generation)?.file.fingerprint == fingerprint else { return nil }
                } else if fingerprint != book.id { return nil }
            }
            let previousStatus = book.status
            if observation == nil || observation?.manualRevision == book.manualStatusRevision {
                if reachedEnd {
                    book.status = .finished
                } else if book.status == .unread || book.status == .wantToRead {
                    book.status = .reading
                }
            }
            let basis = visibleBasis ?? ReaderPositionBasis(current: book.primaryPosition)
            if basis.resolving == nil, let existing = basis.current, existing.location == location,
               book.readingPositions.contains(existing) {
                if book.status != previousStatus { try database.save(book, kind: .book, id: bookID) }
                return existing
            }
            var observed: [String: Int64] = [:]
            try basis.current?.observe(in: &observed)
            try basis.resolving?.observe(in: &observed)
            let known = book.readingPositions.compactMap { $0.revision?.version }
            let version = try database.nextPositionVersion(observing: observed, known: known)
            for position in book.readingPositions where position.revision?.version.deviceID == version.deviceID {
                try position.observe(in: &observed)
            }
            let revision = ReaderPositionRevision(version: version, basedOn: try basis.current?.version(),
                                                  observed: observed)
            let event = ReaderPositionCandidate(location: location, lastReadAt: .now, revision: revision)
            let positions = try ReaderPositionCandidate.reconcile(book.readingPositions + [event])
            book.setReadingPositions(positions)
            try database.save(book, kind: .book, id: bookID)
            return event
        }
    }

    func addCollection(name: String) throws -> ReaderCollection {
        let item = ReaderCollection(name: name)
        let database = try store()
        try database.transaction { try database.save(item, kind: .collection, id: item.id) }
        return item
    }

    func renameCollection(_ item: ReaderCollection, name: String) throws {
        let database = try store()
        try database.transaction {
            guard var current = try database.read(.collection, as: ReaderCollection.self).first(where: {
                $0.id == item.id
            }) else { return }
            current.name = name
            try database.save(current, kind: .collection, id: current.id)
        }
    }

    func deleteCollection(_ id: String) throws {
        let database = try store()
        try database.transaction {
            for entry in try database.read(.membership, as: ReaderCollectionEntry.self) where entry.collectionID == id {
                try database.remove(.membership, id: entry.id)
            }
            try database.remove(.collection, id: id)
        }
    }

    func addBooks(_ bookIDs: [String], to collectionID: String) throws {
        let database = try store()
        try database.transaction {
            guard try database.read(.collection, as: ReaderCollection.self).contains(where: {
                $0.id == collectionID
            }) else { return }
            let current = try currentMemberships(in: collectionID, database: database)
            var included = Set(current.map(\.bookID))
            var last = current.max(by: ReaderCollectionEntry.comesBefore)
            for id in bookIDs where included.insert(id).inserted {
                guard let book = try database.read(.book, id: id, as: ReaderBook.self), book.removedAt == nil
                else { continue }
                var member = ReaderCollectionEntry(collectionID: collectionID, bookID: id, order: 0,
                                                   libraryGeneration: book.libraryGeneration)
                member.place(between: last, and: nil)
                try database.save(member, kind: .membership, id: member.id)
                last = member
            }
        }
    }

    func removeBook(_ bookID: String, from collectionID: String) throws {
        try removeBooks([bookID], from: collectionID)
    }

    func removeBooks(_ bookIDs: Set<String>, from collectionID: String) throws {
        let database = try store()
        try database.transaction {
            for id in bookIDs.sorted() {
                guard let book = try database.read(.book, id: id, as: ReaderBook.self) else { continue }
                let entry = ReaderCollectionEntry(collectionID: collectionID, bookID: id, order: 0,
                                                  libraryGeneration: book.libraryGeneration)
                try database.remove(.membership, id: entry.id)
            }
        }
    }

    func moveBook(_ bookID: String, to placement: ReaderCollectionOrder.Placement, in collectionID: String) throws {
        let database = try store()
        try database.transaction {
            let current = try currentMemberships(in: collectionID, database: database)
                .sorted(by: ReaderCollectionEntry.comesBefore)
            guard let oldIndex = current.firstIndex(where: { $0.bookID == bookID }) else { return }
            var entry = current[oldIndex]
            let others = current.filter { $0.bookID != bookID }
            guard let destination = placement.insertionIndex(in: others), destination != oldIndex else { return }
            let previous = destination == others.startIndex ? nil : others[destination - 1]
            let next = destination == others.endIndex ? nil : others[destination]
            entry.place(between: previous, and: next)
            try database.save(entry, kind: .membership, id: entry.id)
        }
    }

    private func currentMemberships(in collectionID: String, database: ReaderDatabase) throws -> [ReaderCollectionEntry] {
        let books = try database.read(.book, as: ReaderBook.self)
        let generations = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0.generation.number) })
        return try database.read(.membership, as: ReaderCollectionEntry.self).filter {
            $0.collectionID == collectionID && generations[$0.bookID] == ($0.libraryGeneration ?? 0)
        }
    }

    func addBookmark(_ bookmark: ReaderBookmark) throws {
        let database = try store()
        try database.transaction {
            guard let book = try database.read(.book, id: bookmark.bookID, as: ReaderBook.self),
                  book.removedAt == nil, book.generation.number == (bookmark.libraryGeneration ?? 0)
            else { throw ReaderFailure.missingBook }
            try database.save(bookmark, kind: .bookmark, id: bookmark.id)
        }
    }

    func deleteBookmark(_ id: String) throws {
        try deleteBookmarks([id])
    }

    func renameBookmark(_ id: String, in scope: ReaderBookGeneration, title: String) throws -> ReaderBookmark? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let database = try store()
        return try database.transaction {
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, book.removedAt == nil,
                  var bookmark = try database.read(.bookmark, id: id, as: ReaderBookmark.self),
                  bookmark.bookID == scope.bookID, (bookmark.libraryGeneration ?? 0) == scope.number else { return nil }
            bookmark.title = title
            bookmark.hasCustomTitle = true
            try database.save(bookmark, kind: .bookmark, id: bookmark.id)
            return bookmark
        }
    }

    func deleteBookmarks(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        let database = try store()
        try database.transaction {
            for id in ids.sorted() { try database.remove(.bookmark, id: id) }
        }
    }

    func pdfMarks(for bookID: String) throws -> [ReaderPDFMark] {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self) else { return [] }
        return try pdfMarks(for: book.generation, database: database)
    }

    private func pdfMarks(for scope: ReaderBookGeneration, database: ReaderDatabase) throws -> [ReaderPDFMark] {
        return try database.read(.pdfMark, as: ReaderPDFMark.self).filter {
            $0.bookID == scope.bookID && ($0.libraryGeneration ?? 0) == scope.number
        }.sorted(by: ReaderPDFMark.stacksBefore)
    }

    func pdfAnnotationPresentation(for scope: ReaderBookGeneration, embedded: [ReaderPDFEmbeddedAnnotation])
        throws -> ReaderPDFAnnotationPresentation {
        let database = try store()
        return try database.transaction {
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, try !database.isClosed(scope) else { throw ReaderFailure.missingBook }
            return try pdfAnnotationPresentation(for: scope, embedded: embedded, database: database)
        }
    }

    private func pdfAnnotationPresentation(for scope: ReaderBookGeneration, embedded: [ReaderPDFEmbeddedAnnotation],
                                           database: ReaderDatabase) throws -> ReaderPDFAnnotationPresentation {
        let marks = try pdfMarks(for: scope, database: database)
        let live = Set(marks.map(\.id))
        var waitingFor = Set<String>()
        for item in embedded {
            let version = try database.pdfAnnotationVersion(item.id)
            // A known tombstone stays authoritative until an explicit re-add arrives in the record stream.
            if !live.contains(item.id), version != nil { continue }
            let current = version.flatMap(ReaderPDFAnnotationVersion.counter(of:))
            let snapshot = ReaderPDFAnnotationVersion.counter(of: item.version) ?? 0
            if let current {
                if current < snapshot { waitingFor.insert(item.id) }
            } else if live.contains(item.id) || version == nil {
                waitingFor.insert(item.id)
            }
        }
        return .init(marks: marks.filter { !waitingFor.contains($0.id) }, waitingFor: waitingFor,
                     committedWhileWaiting: marks.filter { waitingFor.contains($0.id) })
    }

    func addPDFMarks(_ marks: [ReaderPDFMark]) throws {
        let database = try store()
        try database.transaction {
            for mark in marks {
                try database.save(mark, kind: .pdfMark, id: mark.id)
            }
        }
    }

    func deletePDFMark(_ id: String) throws {
        let database = try store()
        try database.transaction { try database.remove(.pdfMark, id: id) }
    }

    func applyPDFMarkEdits(_ edits: [ReaderPDFMarkEdit], for bookID: String, expectedGeneration: Int = 0) throws {
        let database = try store()
        try database.transaction {
            try applyPDFMarkEdits(edits, for: bookID, expectedGeneration: expectedGeneration, database: database)
        }
    }

    private func applyPDFMarkEdits(_ edits: [ReaderPDFMarkEdit], for bookID: String, expectedGeneration: Int,
                                   database: ReaderDatabase) throws {
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self),
              book.format == .pdf, book.removedAt == nil, book.generation.number == expectedGeneration
        else { throw ReaderFailure.missingBook }
        for edit in edits {
            guard let mark = edit.after ?? edit.before, mark.bookID == bookID,
                  edit.before.map({ $0.bookID == bookID && $0.id == mark.id }) ?? true else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            var expected = edit.before
            expected?.libraryGeneration = book.libraryGeneration
            guard try database.read(.pdfMark, id: mark.id, as: ReaderPDFMark.self) == expected else {
                throw ReaderFailure.pdfMarkChanged
            }
            if var after = edit.after {
                guard after.hasValidGeometry, after.contents.utf8.count <= 32 * 1024 else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                after.libraryGeneration = book.libraryGeneration
                guard after.hasValidNativeIdentity else { throw ReaderFailure.unsupportedPDFEdit }
                try database.save(after, kind: .pdfMark, id: after.id)
            } else {
                try database.remove(.pdfMark, id: mark.id)
            }
        }
    }

    func reorderPDFMark(_ mark: ReaderPDFMark, toFront: Bool, in scope: ReaderBookGeneration) throws {
        let database = try store()
        try database.transaction {
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, book.removedAt == nil else { throw ReaderFailure.missingBook }
            guard mark.bookID == scope.bookID,
                  let stored = try database.read(.pdfMark, id: mark.id, as: ReaderPDFMark.self),
                  stored == mark else { throw ReaderFailure.pdfMarkChanged }
            let pageID = mark.pageID ?? ReaderPDFAnchor.originalID(at: mark.pageIndex)
            let neighbors = try pdfMarks(for: scope, database: database).filter {
                ($0.pageID ?? ReaderPDFAnchor.originalID(at: $0.pageIndex)) == pageID
            }
            guard let edge = toFront ? neighbors.last : neighbors.first, edge.id != mark.id else { return }
            let (order, overflow) = (edge.stackOrder ?? 0).addingReportingOverflow(toFront ? 1 : -1)
            guard !overflow else { throw ReaderFailure.unsupportedPDFEdit }
            var reordered = stored
            reordered.stackOrder = order
            try database.save(reordered, kind: .pdfMark, id: reordered.id)
        }
    }

    func textMarks(for bookID: String) throws -> [ReaderTextMark] {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self) else { return [] }
        return try textMarks(for: book.generation, database: database)
    }

    func textMarks(for scope: ReaderBookGeneration) throws -> [ReaderTextMark] {
        try textMarks(for: scope, database: store())
    }

    private func textMarks(for scope: ReaderBookGeneration, database: ReaderDatabase) throws -> [ReaderTextMark] {
        return try database.read(.textMark, as: ReaderTextMark.self).filter {
            $0.bookID == scope.bookID && ($0.libraryGeneration ?? 0) == scope.number
        }
    }

    func saveTextMark(_ mark: ReaderTextMark) throws {
        guard mark.note.utf8.count <= 32 * 1024 else { throw ReaderFailure.invalidCloudData }
        let database = try store()
        try database.transaction {
            guard let book = try database.read(.book, id: mark.bookID, as: ReaderBook.self),
                  book.removedAt == nil, book.generation.number == (mark.libraryGeneration ?? 0)
            else { throw ReaderFailure.missingBook }
            try database.save(mark, kind: .textMark, id: mark.id)
        }
    }

    func updateTextMark(_ id: String, in scope: ReaderBookGeneration, note: String? = nil,
                        color: ReaderTextMark.Color? = nil, style: ReaderTextMark.Style? = nil) throws {
        if let note, note.utf8.count > 32 * 1024 { throw ReaderFailure.invalidCloudData }
        let database = try store()
        try database.transaction {
            guard try canDownload(scope) else { throw ReaderFailure.missingBook }
            guard let mark = try database.read(.textMark, id: id, as: ReaderTextMark.self) else { return }
            guard mark.bookID == scope.bookID, (mark.libraryGeneration ?? 0) == scope.number else {
                throw ReaderFailure.missingBook
            }
            try database.updateTextMark(id, note: note, color: color, style: style)
        }
    }

    func relocateTextMark(_ id: String, in scope: ReaderBookGeneration, to location: ReaderLocation) throws {
        guard let selector = location.selector, !selector.isEmpty else { throw ReaderFailure.invalidCloudData }
        let database = try store()
        try database.transaction {
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, book.removedAt == nil,
                  let mark = try database.read(.textMark, id: id, as: ReaderTextMark.self),
                  mark.bookID == scope.bookID, (mark.libraryGeneration ?? 0) == scope.number
            else { throw ReaderFailure.missingBook }
            try database.relocateTextMark(id, to: location)
        }
    }

    func deleteTextMark(_ id: String) throws {
        try deleteTextMarks([id])
    }

    func deleteTextMarks(_ ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        let database = try store()
        try database.transaction {
            for id in ids.sorted() { try database.remove(.textMark, id: id) }
        }
    }

    func personalNotes() throws -> [ReaderPersonalNote] {
        try personalNoteShelf().notes
    }

    func excerptCitation(_ excerptID: UUID, in revision: ReaderNoteRevision,
                         original: Bool = false) throws -> ReaderSourceCitation {
        let database = try store()
        guard try database.notePhase(revision.noteID) != .retired,
              let excerpt = revision.excerpts?.first(where: { $0.id == excerptID }) else {
            throw ReaderNoteError.unavailable
        }
        if !original, let replacement = excerpt.replacement { return replacement }
        let fallback = excerpt.draft.citation
        guard case .pdfOCR = fallback.target.anchor, fallback.target.ocrContinuation == nil else { return fallback }
        let saved = try database.read(.noteRevision, id: revision.id.uuidString, as: ReaderNoteRevision.self)
        var candidates = saved.map { [$0.id] } ?? revision.parents
        var visited = Set<UUID>()
        var recovered: ReaderSourceCitation?
        while let id = candidates.popLast() {
            try Task.checkCancellation()
            guard visited.insert(id).inserted,
                  let parent = try database.read(.noteRevision, id: id.uuidString, as: ReaderNoteRevision.self),
                  parent.noteID == revision.noteID,
                  let retained = parent.excerpts?.first(where: { $0.id == excerptID }),
                  excerpt.draft.matchesAcrossOCRVersions(retained.draft) else { continue }
            if retained.draft.target.ocrContinuation != nil {
                let candidate = retained.draft.citation
                if let recovered, candidate != recovered { return fallback }
                recovered = candidate
            } else {
                candidates.append(contentsOf: parent.parents)
            }
        }
        return recovered ?? fallback
    }

    func findExcerptInCurrentEdition(_ excerptID: UUID, in revision: ReaderNoteRevision,
                                     download: @Sendable (OfflineFile) async throws -> Void) async throws
        -> ReaderNoteSourceSearch {
        try await findNoteSourceInCurrentEdition(.excerpt(excerptID), in: revision, download: download)
    }

    func findNoteSourceInCurrentEdition(_ reference: ReaderNoteSourceSearch.Reference, in revision: ReaderNoteRevision,
                                        suppliedText: String? = nil,
                                        download: @Sendable (OfflineFile) async throws -> Void) async throws
        -> ReaderNoteSourceSearch {
        let partition = partitionRevision
        let database = try store()
        let revision = try currentSourceNote(noteID: revision.noteID, revisionID: revision.id)
        let source = try originalNoteSource(reference, in: revision)
        let edition = try currentEdition(for: source, in: database)
        let lease = try acquireReadingLease(for: edition.book.generation)
        defer { withExtendedLifetime(lease) {} }
        let quote: String
        switch reference {
        case .excerpt(let id):
            guard let excerpt = revision.excerpts?.first(where: { $0.id == id })
            else { throw ReaderNoteError.versionsChanged }
            quote = excerpt.draft.quote
        case .answer(let key):
            quote = try await verifiedAnswerSourceText(key, in: revision, suppliedText: suppliedText,
                                                       partition: partition, download: download)
        }
        try await ensureOfflineFile(citationFileRequest(edition), download: download)
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let recognition = edition.book.format == .pdf && !quote.isEmpty && !edition.book.requiresPassword
            ? try cachedPDFRecognition(edition.file.fingerprint, profile: ReaderPDFRecognition.profile(for: [])) : [:]
        let matches = try await ReaderNoteSourceSearch.find(.init(quote: quote, target: source.target),
                                                            in: edition, at: file(forCitation: edition), recognized: recognition)
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        _ = try currentSourceNote(noteID: revision.noteID, revisionID: revision.id)
        try verifyCurrentEdition(edition, for: source, in: database)
        return .init(partition: partition, noteID: revision.noteID, revisionID: revision.id, reference: reference,
                     edition: edition, matches: Array(matches.prefix(ReaderNoteSourceSearch.maximumMatches)),
                     hasMore: matches.count > ReaderNoteSourceSearch.maximumMatches)
    }

    func confirmNoteSource(_ match: UUID, in search: ReaderNoteSourceSearch) async throws -> ReaderNoteRevision {
        guard search.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard let candidate = search.matches.first(where: { $0.id == match }) else {
            throw ReaderAINoteCitationError.passageUnavailable
        }
        let database = try store()
        let initial = try currentSourceNote(noteID: search.noteID, revisionID: search.revisionID)
        let source = try originalNoteSource(search.reference, in: initial)
        try verifyCurrentEdition(search.edition, for: source, in: database)
        let lease = try acquireReadingLease(for: search.edition.book.generation)
        defer { withExtendedLifetime(lease) {} }
        let file = try file(forCitation: search.edition)
        try await Self.verifyCitedBookFile(file, identity: search.edition.file)
        try Task.checkCancellation()
        guard search.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        return try database.transaction {
            let base = try currentSourceNote(noteID: search.noteID, revisionID: search.revisionID)
            try verifyCurrentEdition(search.edition, for: source, in: database)
            let citation = ReaderSourceCitation(source: search.edition.source, target: candidate.target)
            let revision: ReaderNoteRevision
            switch search.reference {
            case .excerpt(let id):
                guard var excerpt = base.excerpts?.first(where: { $0.id == id }) else { throw ReaderNoteError.versionsChanged }
                if citation == (excerpt.replacement ?? source) { return base }
                excerpt.replacement = citation
                revision = try ReaderNoteRevision(noteID: base.noteID, parents: [base], title: base.title,
                                                  source: base.source, updatingExcerpt: excerpt)
            case .answer(let key):
                if citation == base.aiCitation(key) { return base }
                revision = try ReaderNoteRevision(noteID: base.noteID, parents: [base], title: base.title,
                                                  source: base.source, bindingAISource: .init(key: key, replacement: citation))
            }
            try saveNoteRevision(revision, in: database)
            return revision
        }
    }

    private func currentSourceNote(noteID: UUID, revisionID: UUID) throws -> ReaderNoteRevision {
        guard let note = try personalNotes().first(where: { $0.id == noteID }), note.versions.count == 1,
              note.current.id == revisionID else { throw ReaderNoteError.versionsChanged }
        return note.current
    }

    private func originalNoteSource(_ reference: ReaderNoteSourceSearch.Reference, in revision: ReaderNoteRevision)
        throws -> ReaderSourceCitation {
        switch reference {
        case .excerpt(let id):
            guard let excerpt = revision.excerpts?.first(where: { $0.id == id }) else { throw ReaderNoteError.versionsChanged }
            return excerpt.draft.citation
        case .answer(let key):
            guard let citation = revision.aiCitation(key, original: true), citation.source.bookScope != nil
            else { throw ReaderNoteError.versionsChanged }
            return citation
        }
    }

    private func verifiedAnswerSourceText(_ key: ReaderAINoteSourceBinding.Key, in revision: ReaderNoteRevision,
                                          suppliedText: String?, partition: UUID,
                                          download: @Sendable (OfflineFile) async throws -> Void) async throws -> String {
        guard let reference = revision.aiReference(key),
              let block = revision.aiAnswerBlocks?.first(where: { $0.operation == key.operation })
        else { throw ReaderNoteError.versionsChanged }
        func verified(_ text: String) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reference.target.matches(text)
        }
        if let suppliedText {
            guard verified(suppliedText) else { throw ReaderNoteSourceSearch.Failure.textDoesNotMatch }
            return suppliedText
        }
        if let quote = reference.target.reflowLocation?.quote, verified(quote) { return quote }
        let markdown = String(decoding: revision.source[block.noteBytes], as: UTF8.self)
        if let quote = ReaderAICitationReview.completeQuote(for: reference, in: markdown) { return quote }
        let edition: ReaderCitedBookEdition
        do {
            edition = try citedBookEdition(for: reference)
            let lease = try acquireReadingLease(for: edition.book.generation)
            defer { withExtendedLifetime(lease) {} }
            try await ensureOfflineFile(citationFileRequest(edition), download: download)
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            let recognition = reference.target.ocrPages == nil ? [:]
                : try cachedPDFRecognition(edition.file.fingerprint, profile: ReaderPDFRecognition.profile(for: []))
            if let text = try await ReaderNoteSourceSearch.originalText(for: reference.target, in: edition,
                                                                        at: file(forCitation: edition), recognized: recognition),
               verified(text) { return text }
        } catch is CancellationError {
            throw CancellationError()
        } catch ReaderFailure.cloudAccountChanged {
            throw ReaderFailure.cloudAccountChanged
        } catch ReaderAINoteCitationError.protectedPDF {
            throw ReaderAINoteCitationError.protectedPDF
        } catch {
            throw ReaderNoteSourceSearch.Failure.originalTextUnavailable
        }
        throw ReaderNoteSourceSearch.Failure.originalTextUnavailable
    }

    private func currentEdition(for source: ReaderSourceCitation, in database: ReaderDatabase) throws -> ReaderCitedBookEdition {
        guard let bookID = source.source.bookScope?.bookID,
              let book = try database.read(.book, id: bookID, as: ReaderBook.self),
              book.removedAt == nil, try !database.isClosed(book.generation)
        else { throw ReaderAINoteCitationError.sourceUnavailable }
        switch try selectedOfflineRevision(of: book) {
        case .pdf(let revision): return .init(book: book, content: .pdf(revision))
        case .epub(let revision): return .init(book: book, content: .epub(revision))
        case .original, nil: return .init(book: book, content: .original)
        }
    }

    private func verifyCurrentEdition(_ expected: ReaderCitedBookEdition, for source: ReaderSourceCitation,
                                      in database: ReaderDatabase) throws {
        let current = try currentEdition(for: source, in: database)
        guard current.source == expected.source, current.file == expected.file, current.content == expected.content
        else { throw ReaderAINoteCitationError.editionUnavailable }
    }

    private func citationFileRequest(_ edition: ReaderCitedBookEdition) -> OfflineFile {
        switch edition.content {
        case .pdf(let revision): .pdf(revision)
        case .epub(let revision): .epub(revision)
        case .original: .original(edition.book)
        }
    }

    private func file(forCitation edition: ReaderCitedBookEdition) throws -> URL {
        switch edition.content {
        case .pdf(let revision): try file(for: revision)
        case .epub(let revision): try file(for: revision)
        case .original: try file(for: edition.book)
        }
    }

    func noteAttachments(_ noteID: UUID, including references: [ReaderNoteAttachmentReference] = []) throws -> [ReaderNoteAttachment] {
        let ids = Set(references.map(\.id))
        return try store().read(.noteAttachment, as: ReaderNoteAttachment.self).filter { $0.noteID == noteID || ids.contains($0.id) }
    }

    func noteAttachment(_ id: UUID) throws -> ReaderNoteAttachment? {
        try store().read(.noteAttachment, id: id.uuidString, as: ReaderNoteAttachment.self)
    }

    func appendNoteAttachment(_ source: ReaderImportSource, to base: ReaderNoteRevision) async throws -> ReaderNoteRevision {
        let account = partitionRevision
        let id = UUID()
        let filename = source.url.lastPathComponent
        guard ReaderNoteAttachment.isSafeFilename(filename) else { throw ReaderNoteAttachmentError.invalidName }
        let destination = try noteAttachmentURL(id: id, filename: filename)
        let staged = destination.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).import")
        var committed = false
        defer {
            if !committed { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent()) }
        }
        let (fingerprint, size, image) = try await source.coordinatedRead { url, check in
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey])
            guard info.isRegularFile == true else { throw ReaderNoteAttachmentError.invalidFile }
            let (fingerprint, size) = try Self.copyAndHash(source: url, destination: staged, checkCancellation: check)
            return (fingerprint, size, info.contentType?.conforms(to: .image) == true)
        }
        guard account == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        try Task.checkCancellation()
        let attachment = ReaderNoteAttachment(id: id, noteID: base.noteID, filename: filename,
                                               file: .init(fingerprint: fingerprint, bytes: size), isImage: image,
                                               name: filename, revision: try .advancing())
        let database = try store()
        let updated = try database.transaction {
            guard try database.notePhase(base.noteID) == .active else { throw ReaderNoteError.unavailable }
            guard let saved = try database.read(.noteRevision, id: base.id.uuidString, as: ReaderNoteRevision.self),
                  try saved.matchesCompatibleRevision(base) else { throw ReaderNoteError.versionsChanged }
            var markdown = saved.source
            if !markdown.isEmpty { markdown.append(contentsOf: "\n\n".utf8) }
            markdown.append(contentsOf: attachment.markdown.utf8)
            markdown.append(10)
            let updated = try ReaderNoteRevision(noteID: saved.noteID, parents: [saved], title: saved.title, source: markdown)
            try FileManager.default.moveItem(at: staged, to: destination)
            try database.save(attachment, kind: .noteAttachment, id: id.uuidString)
            try saveNoteRevision(updated, in: database)
            return updated
        }
        committed = true
        return updated
    }

    func renameNoteAttachment(_ id: UUID, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReaderNoteAttachment.isSafeFilename(name) else { throw ReaderNoteAttachmentError.invalidName }
        let database = try store()
        try database.transaction {
            guard var attachment = try noteAttachment(id) else { throw ReaderNoteAttachmentError.notDownloaded }
            guard attachment.name != name else { return }
            attachment.name = name
            attachment.revision = try .advancing(after: attachment.revision)
            try database.save(attachment, kind: .noteAttachment, id: id.uuidString)
        }
    }

    func file(for attachment: ReaderNoteAttachment, verify: Bool = true) throws -> URL {
        guard let current = try noteAttachment(attachment.id), current.sameFile(as: attachment) else {
            throw ReaderNoteAttachmentError.notDownloaded
        }
        let url = try noteAttachmentURL(id: attachment.id, filename: attachment.filename, createDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { throw ReaderNoteAttachmentError.notDownloaded }
        if verify { try Self.verifyNoteAttachment(attachment, at: url) }
        return url
    }

    func prepareNoteAttachmentPreview(_ attachment: ReaderNoteAttachment) throws -> ReaderNoteAttachmentPreview {
        let workspace = try ReaderBackupWorkspace()
        let target = workspace.directory.appending(path: attachment.filename)
        try store().transaction {
            let source = try file(for: attachment, verify: false)
            do { try FileManager.default.linkItem(at: source, to: target) }
            catch { _ = try Self.copyAndHash(source: source, destination: target) }
        }
        try Self.verifyNoteAttachment(attachment, at: target)
        return .init(workspace: workspace, url: target)
    }

    func noteAttachmentDownloadCache(for attachment: ReaderNoteAttachment) throws -> ReaderCloudDownloadCache {
        guard attachment.isValid else { throw ReaderFailure.invalidCloudData }
        return .noteAttachment(in: try root().standardizedFileURL, attachment: attachment)
    }

    func reclaimableCloudNoteAttachments(after cursor: UUID?, limit: Int) throws -> [ReaderNoteAttachment] {
        guard limit > 0 else { return [] }
        let candidates = try store().reclaimableNoteAttachments()
        return Array(candidates.filter { attachment in
            cursor.map { attachment.id.uuidString > $0.uuidString } ?? true
        }.sorted { $0.id.uuidString < $1.id.uuidString }.prefix(limit))
    }

    func canReclaimCloudNoteAttachment(_ attachment: ReaderNoteAttachment) throws -> Bool {
        try store().reclaimableNoteAttachments().contains { $0.sameFile(as: attachment) }
    }

    func reclaimableNoteAttachmentCaches(after cursor: UUID?, limit: Int) throws -> [ReaderNoteAttachment] {
        guard limit > 0 else { return [] }
        let candidates = try store().reclaimableNoteAttachments().sorted { $0.id.uuidString < $1.id.uuidString }
        var cached: [ReaderNoteAttachment] = []
        for attachment in candidates where cursor.map({ attachment.id.uuidString > $0.uuidString }) ?? true {
            try Task.checkCancellation()
            let url = try noteAttachmentURL(id: attachment.id, filename: attachment.filename, createDirectory: false)
            let cache = try noteAttachmentDownloadCache(for: attachment)
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                || FileManager.default.fileExists(atPath: cache.directory.path) else { continue }
            cached.append(attachment)
            if cached.count == limit { break }
        }
        return cached
    }

    func reclaimNoteAttachmentCaches(_ verified: [ReaderNoteAttachment]) throws -> Bool {
        guard !verified.isEmpty else { return false }
        let database = try store()
        return try database.transaction {
            // Sync and editing can both publish new references during CloudKit verification.
            let candidates = Dictionary(uniqueKeysWithValues: try database.reclaimableNoteAttachments().map { ($0.id, $0) })
            var changed = false
            for attachment in verified {
                try Task.checkCancellation()
                guard candidates[attachment.id]?.sameFile(as: attachment) == true else { continue }
                let cache = try noteAttachmentDownloadCache(for: attachment)
                guard cache.claim() else { continue }
                defer { cache.release() }
                do {
                    try FileManager.default.removeItem(at: cache.directory)
                    changed = true
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
                let url = try noteAttachmentURL(id: attachment.id, filename: attachment.filename, createDirectory: false)
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let removed = try url.withUnsafeFileSystemRepresentation { path in
                    guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
                    if Darwin.unlink(path) == 0 { return true }
                    let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                    if code == .ENOENT { return false }
                    throw POSIXError(code)
                }
                changed = changed || removed
            }
            return changed
        }
    }

    func installNoteAttachment(_ source: URL, for attachment: ReaderNoteAttachment) throws -> URL {
        guard let current = try noteAttachment(attachment.id), current.sameFile(as: attachment) else {
            throw ReaderNoteAttachmentError.notDownloaded
        }
        let url = try noteAttachmentURL(id: attachment.id, filename: attachment.filename)
        let stage = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (fingerprint, size) = try Self.copyAndHash(source: source, destination: stage)
        guard attachment.file.fingerprint == fingerprint, attachment.file.bytes == size else {
            throw ReaderNoteAttachmentError.integrity
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: stage)
        } else {
            try FileManager.default.moveItem(at: stage, to: url)
        }
        return url
    }

    private func noteAttachmentURL(id: UUID, filename: String, createDirectory: Bool = true) throws -> URL {
        guard ReaderNoteAttachment.isSafeFilename(filename) else { throw ReaderNoteAttachmentError.invalidName }
        let directory = try root().appending(path: "Note Attachments", directoryHint: .isDirectory)
            .appending(path: id.uuidString, directoryHint: .isDirectory)
        if createDirectory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return directory.appending(path: filename)
    }

    private static func verifyNoteAttachment(_ attachment: ReaderNoteAttachment, at url: URL) throws {
        let (fingerprint, size) = try hashBookFile(url)
        guard attachment.file.fingerprint == fingerprint, attachment.file.bytes == size else {
            throw ReaderNoteAttachmentError.integrity
        }
    }

    // Recheck the frozen passages, not just the note that contains them.
    private func validateWritingSources(_ revision: ReaderNoteRevision, within range: Range<Int>? = nil) throws {
        let db = try store()
        var pending = [(revision, range ?? 0..<revision.source.count)]
        var checked = [UUID: Set<Range<Int>>]()
        while let (note, span) = pending.popLast() {
            try Task.checkCancellation()
            guard checked[note.id, default: []].insert(span).inserted else { continue }
            guard !note.isPrivate, try db.notePhase(note.noteID) == .active else { throw ReaderNoteError.unavailable }
            for excerpt in note.excerpts ?? [] where excerpt.noteBytes.overlaps(span) && !excerpt.draft.quote.isEmpty {
                try validateExcerptSource(excerpt.draft)
            }
            for source in note.assemblySources ?? [] {
                if let bytes = source.bytes {
                    guard source.passage(in: note.source) != nil else { throw ReaderNoteError.invalidExcerpt }
                    guard bytes.overlaps(span) else { continue }
                } else {
                    // A duplicate can lose its unique location without losing the copied material.
                    let marker = Data((ReaderAssembly.Source.marker + source.label).utf8)
                    // The selected quote and its label are separate Markdown blocks.
                    guard note.source.range(of: marker) != nil else { continue }
                }
                let cited = try citedNote(for: source.citation.target)
                pending.append((cited.revision, cited.sourceBytes))
            }
        }
    }

    func validatePublicNote(_ revision: ReaderNoteRevision) throws {
        try Task.checkCancellation()
        guard !revision.isPrivate else { throw ReaderNoteError.unavailable }
        let db = try store()
        guard try db.hasActiveNote(revision.noteID, publicOnly: true) else { throw ReaderNoteError.versionsChanged }
        let stored = try db.read(.noteRevision, id: revision.id.uuidString, as: ReaderNoteRevision.self)
        // Concurrent appends can produce a deterministic virtual merge revision.
        let saved = try stored ?? currentSourceNote(noteID: revision.noteID, revisionID: revision.id)
        guard try saved.matchesCompatibleRevision(revision) else { throw ReaderNoteError.versionsChanged }
        try validateWritingSources(saved)
    }

    struct RelatedDocument: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let revision: UUID
        let title: String
        let digest: Data
        var path: String { "related/" + id.uuidString + ".md" }
    }

    func relatedDocuments(_ revision: ReaderNoteRevision) throws -> [RelatedDocument] {
        try validatePublicNote(revision)
        let notes = try personalNotes()
        var ids = Set((revision.wikiLinkBindings ?? []).map(\.targetNoteID))
        for source in revision.assemblySources ?? [] {
            if case .note(let id) = source.citation.source { ids.insert(id) }
        }
        return notes.compactMap { note in
            guard ids.contains(note.id), note.id != revision.noteID, note.versions.count == 1,
                  !note.current.isPrivate, (try? validatePublicNote(note.current)) != nil else { return nil }
            return RelatedDocument(id: note.id, revision: note.current.id, title: note.displayTitle, digest: note.current.sourceDigest)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func prepareNoteExport(_ revision: ReaderNoteRevision, includeCitations: Bool = false,
                           related: [RelatedDocument] = [],
                           download: (@Sendable (ReaderNoteAttachment) async throws -> Void)? = nil) async throws -> ReaderNoteExport {
        try validatePublicNote(revision)
        let references = ReaderNoteAttachmentReference.read(revision.markdown)
        guard includeCitations || !references.isEmpty || !related.isEmpty else { return .init(source: revision.source, workspace: nil) }
        let account = partitionRevision
        let workspace = try ReaderBackupWorkspace()
        let catalog = try Dictionary(uniqueKeysWithValues: noteAttachments(revision.noteID, including: references).map { ($0.id, $0) })
        var unavailable = Set<String>()
        var copied = Set<UUID>()
        for reference in references {
            try Task.checkCancellation()
            guard let attachment = catalog[reference.id], reference.matches(attachment) else {
                unavailable.insert(reference.filename)
                continue
            }
            guard copied.insert(attachment.id).inserted else { continue }
            do {
                let source: URL
                do { source = try file(for: attachment) }
                catch {
                    guard let download else { throw error }
                    try await download(attachment)
                    guard account == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
                    source = try file(for: attachment)
                }
                let directory = workspace.directory.appending(path: "attachments", directoryHint: .isDirectory)
                    .appending(path: attachment.id.uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let target = directory.appending(path: attachment.filename)
                do { try FileManager.default.linkItem(at: source, to: target) }
                catch {
                    let (hash, size) = try Self.copyAndHash(source: source, destination: target)
                    guard hash == attachment.file.fingerprint, size == attachment.file.bytes else {
                        throw ReaderNoteAttachmentError.integrity
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch ReaderFailure.cloudAccountChanged {
                throw ReaderFailure.cloudAccountChanged
            } catch {
                unavailable.insert(attachment.name)
            }
        }
        guard unavailable.isEmpty else { throw ReaderNoteAttachmentError.missing(unavailable.sorted()) }
        try validatePublicNote(revision)
        if includeCitations {
            let sources = revision.assemblySources ?? []
            let knowledge = try knowledgeNoteSources(scope: account, note: revision.noteID, markdown: revision.markdown)
            for set in knowledge {
                for link in set.links { _ = try knowledgeNoteLocation(scope: account, link: link) }
            }
            guard !revision.hasUnmappedAssembly, !knowledge.isEmpty || !sources.isEmpty || !(revision.comparisonSources ?? []).isEmpty ||
                  !(revision.excerpts ?? []).isEmpty || !related.isEmpty else {
                throw ReaderNoteError.invalidExcerpt
            }
            let notes = try personalNotes()
            for source in sources {
                let cited = try checkAssemblySource(source, in: revision).revision
                guard let note = notes.first(where: { $0.id == cited.noteID }),
                      note.versions.count == 1, !note.current.isPrivate, !cited.isPrivate else {
                    throw ReaderNoteError.unavailable
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(sources).write(to: workspace.directory.appending(path: "citations.json"), options: .atomic)
            var locations = (revision.excerpts ?? []).map(\.draft.citation)
            for entry in revision.comparisonSources ?? [] {
                guard entry.matches(revision.markdown) else { throw ReaderNoteError.invalidExcerpt }
                switch entry.citation.source {
                case .note(let id):
                    guard let note = notes.first(where: { $0.id == id }), note.versions.count == 1,
                          !note.current.isPrivate else { throw ReaderNoteError.unavailable }
                    _ = try citedNote(for: entry.citation.target)
                case .book:
                    _ = try citedBookEdition(for: entry.citation)
                }
                locations.append(entry.citation)
            }
            try encoder.encode(knowledge).write(to: workspace.directory.appending(path: "knowledge.json"), options: .atomic)
            try encoder.encode(locations).write(to: workspace.directory.appending(path: "locations.json"), options: .atomic)
        }
        if !related.isEmpty {
            let available = try relatedDocuments(revision)
            guard related.count <= 64, Set(related.map(\.id)).count == related.count,
                  related.allSatisfy(available.contains) else { throw ReaderNoteError.versionsChanged }
            try FileManager.default.createDirectory(at: workspace.directory.appending(path: "related"), withIntermediateDirectories: true)
            for item in related {
                let current = try currentSourceNote(noteID: item.id, revisionID: item.revision)
                try current.source.write(to: workspace.directory.appending(path: item.path), options: .atomic)
            }
            try JSONEncoder().encode(related).write(to: workspace.directory.appending(path: "documents.json"), options: .atomic)
        }
        try revision.source.write(to: workspace.directory.appending(path: "Note.md"), options: .atomic)
        return .init(source: revision.source, workspace: workspace)
    }

    func contentForNoteEmbed(_ embed: ReaderNoteEmbed, from origin: ReaderNoteRevision, source: String,
                             trail: [UUID]) async throws -> ReaderNoteEmbedContent {
        let database = try store()
        let shelf = try personalNoteShelf()
        guard let current = shelf.notes.first(where: { $0.id == origin.noteID }), current.current.isPrivate == origin.isPrivate,
              let occurrence = embed.match.sourceBytes(in: source) else { return .unavailable }
        let target: ReaderNoteEmbedBinding.Target
        if let saved = origin.embedBinding(at: occurrence, in: Data(source.utf8)) {
            target = saved.target
        } else {
            let choices = try noteEmbedCandidates(embed, sourceID: origin.noteID, isPrivate: origin.isPrivate,
                                                  shelf: shelf, database: database)
            if choices.count > 1 { return .choose(choices) }
            guard let choice = choices.first else { return .unavailable }
            target = choice.target
        }
        switch target {
        case .note(let id, let block):
            if trail.contains(id) { return .cycle }
            if trail.count >= 8 { return .nestingLimit }
            let link = ReaderNoteLinkBinding(source: occurrence, targetNoteID: id, targetBlock: block)
            guard let destination = link.destination(from: origin, notes: shelf.notes, notebooks: shelf.notebooks),
                  let saved = shelf.notes.first(where: { $0.id == id })?.current else { return .unavailable }
            let slice = ReaderNoteLinkPreview.Target(destination: destination, revision: saved, anchor: embed.match.target.anchor)
            return .note(destination, saved, slice.sourceSpan)
        case .pdf(let page):
            let partition = partitionRevision
            guard let edition = try pdfEditionForNoteEmbed(page), let index = pdfEmbedIndex(page, edition: edition)
            else { return .unavailable }
            if edition.book.requiresPassword { return .restricted }
            let file: URL
            do { file = try localPDFForNoteEmbed(edition) }
            catch ReaderFailure.missingBook { return .pdfNeedsDownload(edition.book.title, index + 1, page) }
            let lease = try acquireReadingLease(for: edition.book.generation)
            defer { withExtendedLifetime(lease) {} }
            let stamp = try FileStamp(file)
            let preview: Data?
            do { preview = try await Self.noteEmbedImage(file: file, edition: edition, index: index) }
            catch ReaderAINoteCitationError.protectedPDF { return .restricted }
            try Task.checkCancellation()
            guard partition == partitionRevision, try database.notePhase(origin.noteID) == .active,
                  let verified = try pdfEditionForNoteEmbed(page), verified.file == edition.file,
                  try localPDFForNoteEmbed(verified) == file, try FileStamp(file) == stamp,
                  pdfEmbedIndex(page, edition: verified) == index, let image = preview else { return .unavailable }
            if verified.book.requiresPassword { return .restricted }
            return .pdf(verified.book.title, index + 1, page, image)
        }
    }

    func downloadPDFForNoteEmbed(_ page: ReaderNotePDFEmbed,
                                 download: @Sendable (OfflineFile) async throws -> Void) async throws {
        let partition = partitionRevision
        guard let edition = try pdfEditionForNoteEmbed(page), pdfEmbedIndex(page, edition: edition) != nil
        else { throw ReaderAINoteCitationError.editionUnavailable }
        guard !edition.book.requiresPassword else { throw ReaderAINoteCitationError.protectedPDF }
        let lease = try acquireReadingLease(for: edition.book.generation)
        defer { withExtendedLifetime(lease) {} }
        let request: OfflineFile = if case .pdf(let revision) = edition.content { .pdf(revision) }
        else { .original(edition.book) }
        try await ensureOfflineFile(request, download: download)
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard let verified = try pdfEditionForNoteEmbed(page), verified.file == edition.file
        else { throw ReaderAINoteCitationError.editionUnavailable }
    }

    func confirmNoteEmbed(_ target: ReaderNoteEmbedBinding.Target, occurrence: Range<Int>, in revisionID: UUID,
                          noteID: UUID) throws -> ReaderNoteRevision {
        let database = try store()
        return try database.transaction {
            let shelf = try personalNoteShelf()
            guard let origin = shelf.notes.first(where: { $0.id == noteID })?.current, origin.id == revisionID,
                  let embed = ReaderNoteEmbed.matches(in: origin.source).first(where: {
                      $0.match.sourceBytes(in: origin.markdown) == occurrence
                  }) else { throw ReaderNoteError.versionsChanged }
            if let saved = origin.embedBinding(at: occurrence, in: origin.source) {
                guard saved.target == target else { throw ReaderNoteError.versionsChanged }
                return origin
            }
            let matches = try noteEmbedCandidates(embed, sourceID: noteID, isPrivate: origin.isPrivate,
                                                  shelf: shelf, database: database)
            guard matches.contains(where: { $0.target == target }), try canSaveEmbedBinding(target) else {
                throw ReaderNoteError.versionsChanged
            }
            let binding = ReaderNoteEmbedBinding(noteBytes: occurrence, target: target)
            let saved = try ReaderNoteRevision(noteID: noteID, parents: [origin], title: origin.title,
                                               source: origin.source, embedding: [binding])
            try saveNoteRevision(saved, in: database)
            return saved
        }
    }

    private func automaticNoteEmbeds(in source: Data, noteID: UUID, privateNote: Bool,
                                     database: ReaderDatabase) throws -> [ReaderNoteEmbedBinding] {
        let embeds = ReaderNoteEmbed.matches(in: source)
        guard !embeds.isEmpty else { return [] }
        let shelf = try personalNoteShelf()
        let markdown = String(decoding: source, as: UTF8.self)
        return try embeds.compactMap { embed in
            let candidates = try noteEmbedCandidates(embed, sourceID: noteID, isPrivate: privateNote,
                                                      shelf: shelf, database: database)
            guard candidates.count == 1, let target = candidates.first?.target,
                  let span = embed.match.sourceBytes(in: markdown), try canSaveEmbedBinding(target) else { return nil }
            return .init(noteBytes: span, target: target)
        }
    }

    private func noteEmbedCandidates(_ embed: ReaderNoteEmbed, sourceID: UUID, isPrivate: Bool,
                                     shelf: ReaderNoteShelf, database: ReaderDatabase) throws -> [ReaderNoteEmbedContent.Candidate] {
        if !embed.isPDF {
            let destinations = embed.match.target.destinations(from: sourceID, isPrivate: isPrivate, notes: shelf.notes,
                                                               notebooks: shelf.notebooks)
            return destinations.compactMap { destination in
                guard let revision = shelf.notes.first(where: { $0.id == destination.noteID })?.current,
                      let link = ReaderNoteLinkBinding(source: 0..<0, destination: destination, revision: revision) else { return nil }
                let detail = destination.line.map { destination.notebook + " · " + String(appLocalized: "Line \($0)") } ?? destination.notebook
                return .init(target: .note(link.targetNoteID, link.targetBlock), title: destination.title, detail: detail,
                             id: destination.noteID.uuidString + ":\(destination.id.sourceBytes?.lowerBound ?? 0)")
            }
        }
        guard let page = embed.physicalPage else { return [] }
        let name = ReaderNoteWikiLink.key(embed.name)
        let stem = String(name.dropLast(4))
        return try database.read(.book, as: ReaderBook.self).compactMap { book in
            guard book.format == .pdf, book.removedAt == nil, try !database.isClosed(book.generation),
                  (book.supersededByPDFOriginal == nil || book.id == stem),
                  book.pdfImportName.map(ReaderNoteWikiLink.key) == name || book.id == stem
                    || ReaderNoteWikiLink.key(book.title) == stem || ReaderNoteWikiLink.key(book.title) == name
                    || book.originalTitle.map(ReaderNoteWikiLink.key) == stem else { return nil }
            let target: ReaderNotePDFEmbed
            if let id = book.pdfRevisionID {
                guard let revision = try pdfRevision(id, for: book.id), page <= revision.pages.count else { return nil }
                target = .init(book: book.generation, revision: revision.id.lowercased(),
                               fingerprint: revision.file.fingerprint, pageID: revision.pages[page - 1])
            } else {
                target = .init(book: book.generation, revision: nil, fingerprint: book.id,
                               pageID: ReaderPDFAnchor.originalID(at: page - 1))
            }
            return .init(target: .pdf(target), title: book.title, detail: book.pdfImportName ?? String(book.id.prefix(8)),
                         id: book.id)
        }.sorted { ($0.title, $0.id) < ($1.title, $1.id) }
    }

    private func canSaveEmbedBinding(_ target: ReaderNoteEmbedBinding.Target) throws -> Bool {
        guard case .pdf(let page) = target else { return true }
        guard let edition = try pdfEditionForNoteEmbed(page), !edition.book.requiresPassword,
              let index = pdfEmbedIndex(page, edition: edition) else { return false }
        let file: URL
        do { file = try localPDFForNoteEmbed(edition) }
        catch ReaderFailure.missingBook { return false }
        guard let pdf = PDFCatalogSource(url: file), pdf.permitsUnencryptedCopying else { return false }
        return index >= 0 && index < pdf.pageCount
    }

    private func localPDFForNoteEmbed(_ edition: ReaderCitedBookEdition) throws -> URL {
        if case .pdf(let revision) = edition.content { return try file(for: revision) }
        return try file(for: edition.book)
    }

    private func pdfEditionForNoteEmbed(_ page: ReaderNotePDFEmbed) throws -> ReaderCitedBookEdition? {
        do {
            return try citedBookEdition(for: page.citation(label: "PDF"))
        } catch ReaderAINoteCitationError.sourceUnavailable {
            return nil
        } catch ReaderAINoteCitationError.editionUnavailable {
            return nil
        }
    }

    private func pdfEmbedIndex(_ page: ReaderNotePDFEmbed, edition: ReaderCitedBookEdition) -> Int? {
        if case .pdf(let revision) = edition.content { return revision.pages.firstIndex(of: page.pageID) }
        return ReaderPDFAnchor.originalIndex(of: page.pageID)
    }

    @concurrent
    private static func noteEmbedImage(file: URL, edition: ReaderCitedBookEdition, index: Int) async throws -> Data? {
        let source = try ReaderCitedPDFSource(file: file, edition: edition)
        guard !source.reader.isEncrypted, source.reader.allowsCopying else {
            throw ReaderAINoteCitationError.protectedPDF
        }
        guard source.ids.indices.contains(index) else { return nil }
        let number = index + 1
        let size = try source.reader.geometry(number).pageSize
        let width = 1_280 * (size.width / max(size.width, size.height))
        let renderer = try PDFMetalDocument(data: source.data)
        let pixels = try await renderer.pageRaster(page: number, width: width)
        return try pixels.pngData()
    }

    func personalNoteGraph(isPrivate: Bool, focus: UUID? = nil) throws -> ReaderNoteGraph {
        let shelf = try personalNoteShelf()
        let notes = shelf.notes.filter { $0.current.isPrivate == isPrivate }
        if let focus, !notes.contains(where: { $0.id == focus }) { throw ReaderNoteError.unavailable }
        let space = ReaderNoteLinks.Space(notes: notes, notebooks: shelf.notebooks)
        let notebooks = Dictionary(uniqueKeysWithValues: shelf.notebooks.map { ($0.id, $0.name) })
        let tags = Dictionary(uniqueKeysWithValues: shelf.tags.map { ($0.id, $0.name) })
        let database = try store()
        return try database.transaction {
            var nodes: [ReaderNoteGraph.Node] = []
            var edges: Set<ReaderNoteGraph.Edge> = []
            for note in notes {
                try Task.checkCancellation()
                let revision = note.current
                let title = note.displayTitle
                let notebook = notebooks[note.notebookID] ?? ReaderNotebook.defaultNotebook.name
                let labels = note.tagIDs.compactMap { id in tags[id].map { ReaderNoteGraph.Label(id: id.uuidString, title: $0) } }
                    .sorted { ($0.title, $0.id) < ($1.title, $1.id) }
                let path = revision.declaredMarkdownPath ?? (isPrivate ? nil : note.id.uuidString + ".md")
                nodes.append(.init(id: note.id, title: title, notebook: .init(id: note.notebookID.uuidString, title: notebook),
                                   tags: labels, path: path))
                let index = try database.noteLinkIndex(for: revision)
                let bindings = Dictionary(uniqueKeysWithValues: (revision.wikiLinkBindings ?? []).map { ($0.noteBytes, $0) })
                for link in index.links {
                    let destinations = space.destinations(for: link, from: note, binding: bindings[link.range])
                    if destinations.count == 1, let target = destinations.first {
                        edges.insert(.init(source: note.id, target: target.noteID))
                    }
                }
            }
            return .init(nodes: nodes.sorted { $0.id.uuidString < $1.id.uuidString }, edges: edges, focus: focus)
        }
    }

    func personalNoteLinks(for noteID: UUID) throws -> ReaderNoteLinks {
        let shelf = try personalNoteShelf()
        guard let note = shelf.notes.first(where: { $0.id == noteID }) else { throw ReaderNoteError.unavailable }
        let space = ReaderNoteLinks.Space(notes: shelf.notes.filter { $0.current.isPrivate == note.current.isPrivate },
                                          notebooks: shelf.notebooks)
        let database = try store()
        return try database.transaction {
            var outgoing: [ReaderNoteLinks.Outgoing] = []
            var backlinks: [ReaderNoteLinks.Passage] = []
            var mentions: [ReaderNoteLinks.Mention] = []
            for source in space.notes {
                try Task.checkCancellation()
                let revision = source.current
                let index = try database.noteLinkIndex(for: revision)
                let bindings = Dictionary(uniqueKeysWithValues: (revision.wikiLinkBindings ?? []).map { ($0.noteBytes, $0) })
                for link in index.links {
                    let destinations = space.destinations(for: link, from: source, binding: bindings[link.range])
                    guard source.id == noteID || (destinations.count == 1 && destinations[0].noteID == noteID) else { continue }
                    let literal = String(decoding: revision.source[link.range], as: UTF8.self)
                    let passage = ReaderNoteLinks.Passage(revision: revision, range: link.range, label: literal)
                    if source.id == noteID { outgoing.append(.init(passage: passage, destinations: destinations)) }
                    if destinations.count == 1, destinations[0].noteID == noteID { backlinks.append(passage) }
                }
                if source.id != noteID { mentions += space.mentions(for: noteID, from: revision, in: index) }
            }
            return .init(outgoing: outgoing, backlinks: backlinks, mentions: mentions)
        }
    }

    func linkPersonalNoteMention(_ passage: ReaderNoteLinks.Passage,
                                 to destination: ReaderNoteWikiLink.Destination) throws -> ReaderNoteRevision {
        let database = try store()
        return try database.transaction {
            let shelf = try personalNoteShelf()
            guard let source = shelf.notes.first(where: { $0.id == passage.noteID }), source.current.id == passage.id.revision,
                  let target = shelf.notes.first(where: { $0.id == destination.noteID }),
                  target.current.id == destination.id.revision, target.current.isPrivate == source.current.isPrivate else {
                throw ReaderNoteError.versionsChanged
            }
            let revision = source.current
            let space = ReaderNoteLinks.Space(notes: shelf.notes.filter { $0.current.isPrivate == revision.isPrivate },
                                              notebooks: shelf.notebooks)
            let index = try database.noteLinkIndex(for: revision)
            guard space.mentions(for: target.id, from: revision, in: index).contains(where: {
                $0.passage == passage && $0.candidates.contains(destination)
            }) else { throw ReaderNoteError.versionsChanged }
            let reference = "[[" + space.reference(for: target, mention: passage.label) + "]]"
            let range = passage.id.range
            let insertion = range.lowerBound..<(range.lowerBound + reference.utf8.count)
            var markdown = revision.source
            markdown.replaceSubrange(range, with: reference.utf8)
            guard let binding = ReaderNoteLinkBinding(source: insertion, destination: destination, revision: target.current) else {
                throw ReaderNoteError.versionsChanged
            }
            let linked = try ReaderNoteRevision(noteID: revision.noteID, parents: [revision], title: revision.title,
                                                source: markdown, confirming: binding)
            try saveNoteRevision(linked, in: database)
            return linked
        }
    }

    func searchPersonalNotes(_ query: String, visibleRevisions: Set<UUID>) throws -> [ReaderNoteSearchHit] {
        try Task.checkCancellation()
        let query = ReaderSearchText.normalize(query)
        guard !query.isEmpty, !visibleRevisions.isEmpty else { return [] }
        let database = try store()
        let notes = try personalNoteShelf().notes
        return try database.searchPersonalNotes(query, revisions: notes.flatMap(\.versions), visible: visibleRevisions)
    }

    func personalNoteShelf() throws -> ReaderNoteShelf {
        let database = try store()
        let history = Dictionary(grouping: try database.read(.noteRevision, as: ReaderNoteRevision.self), by: \.noteID)
        let states = try Dictionary(uniqueKeysWithValues: database.read(.noteLifecycle, as: ReaderNoteLifecycle.self).map { ($0.noteID, $0) })
        let notes = try ReaderPersonalNote.grouped(history.filter { states[$0.key]?.phase != .retired }.values.flatMap { $0 })
        let markers = Dictionary(grouping: try database.read(.noteRevisionRetirement, as: ReaderRetiredNoteRevision.self), by: \.noteID)
        let active = notes.filter { (states[$0.id]?.phase ?? .active) == .active }
        let trash = notes.filter { states[$0.id]?.phase == .trashed }.sorted {
            (states[$0.id]?.changedAt ?? .distantPast, $0.id.uuidString) > (states[$1.id]?.changedAt ?? .distantPast, $1.id.uuidString)
        }
        let recoveries = states.values.compactMap { state -> ReaderPersonalNote? in
            guard state.phase == .retired, let revisions = history[state.noteID] else { return nil }
            let drafts = state.recoverableVersions(history: revisions, markers: markers[state.noteID] ?? []).filter {
                history[ReaderNoteRevision.recoveredNoteID(for: $0.id)] == nil
            }
            return drafts.isEmpty ? nil : ReaderPersonalNote(id: state.noteID, versions: drafts)
        }.sorted {
            ($0.current.modifiedAt, $0.id.uuidString) > ($1.current.modifiedAt, $1.id.uuidString)
        }
        return try ReaderNoteShelf(notes: active, trashed: trash, recoveries: recoveries,
                                   notebooks: database.read(.notebook, as: ReaderNotebook.self),
                                   placements: database.read(.notePlacement, as: ReaderNotePlacement.self),
                                   tags: database.read(.noteTag, as: ReaderNoteTag.self),
                                   links: database.read(.noteTagLink, as: ReaderNoteTagLink.self),
                                   pins: database.read(.notePin, as: ReaderNotePin.self),
                                   attachmentRevisions: Set(database.read(.noteAttachment, as: ReaderNoteAttachment.self)
                                    .map { $0.revision.id }))
    }

    func trashPersonalNote(_ id: UUID) throws {
        try setPersonalNotePhase([id], from: .active, to: .trashed)
    }

    func trashPersonalNotes(_ ids: [UUID], scope: UUID) throws {
        guard scope == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        try setPersonalNotePhase(ids, from: .active, to: .trashed)
    }

    func restoreTrashedPersonalNote(_ id: UUID) throws {
        try setPersonalNotePhase([id], from: .trashed, to: .active)
    }

    func retirePersonalNote(_ id: UUID) throws {
        try setPersonalNotePhase([id], from: .trashed, to: .retired)
    }

    private func setPersonalNotePhase(_ ids: [UUID], from expected: ReaderNoteLifecycle.Phase,
                                      to phase: ReaderNoteLifecycle.Phase) throws {
        let database = try store()
        try database.transaction {
            let shelf = try personalNoteShelf()
            let notes = expected == .active ? shelf.notes : shelf.trashed
            for id in ids {
                let previous = try database.read(.noteLifecycle, id: id.uuidString, as: ReaderNoteLifecycle.self)
                if previous?.phase == phase { continue }
                guard (previous?.phase ?? .active) == expected,
                      let note = notes.first(where: { $0.id == id }) else { throw ReaderNoteError.unavailable }
                let seen = phase == .retired ? note.versions.flatMap { version -> [UUID] in
                    if case .merge = version.appendHistory { return version.parents }
                    return [version.id]
                } : []
                let state = ReaderNoteLifecycle(noteID: id, phase: phase, changedAt: .now,
                                                frontier: Set(seen).sorted { $0.uuidString < $1.uuidString },
                                                revision: try .advancing(after: previous?.revision))
                guard state.isValid else { throw ReaderNoteError.tooLarge }
                if phase == .active,
                   let placement = try database.read(.notePlacement, id: id.uuidString, as: ReaderNotePlacement.self),
                   let notebook = try database.read(.notebook, id: placement.notebookID.uuidString, as: ReaderNotebook.self),
                   notebook.redirect != nil {
                    try setNotePlacement(id, notebookID: ReaderNotebook.defaultID, in: database)
                }
                try database.save(state, kind: .noteLifecycle, id: id.uuidString)
            }
            if phase == .retired { try database.reconcileRetiredNoteRevisions() }
        }
    }

    func restorePersonalNoteDraft(_ revisionID: UUID, from noteID: UUID) throws -> UUID {
        let database = try store()
        return try database.transaction {
            guard let original = try database.read(.noteRevision, id: revisionID.uuidString, as: ReaderNoteRevision.self),
                  original.noteID == noteID else { throw ReaderNoteError.unavailable }
            let copy = ReaderNoteRevision(recovering: original)
            if try database.read(.noteRevision, id: copy.id.uuidString, as: ReaderNoteRevision.self) != nil { return copy.noteID }
            let shelf = try personalNoteShelf()
            guard let recovery = shelf.recoveries.first(where: { $0.id == noteID }),
                  recovery.versions.contains(where: { $0.id == revisionID }) else { throw ReaderNoteError.unavailable }
            try saveNoteRevision(copy, in: database)
            try setNotePlacement(copy.noteID, notebookID: recovery.notebookID, in: database)
            return copy.noteID
        }
    }

    func createNotebook(_ title: String) throws -> ReaderNotebook {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReaderNotebook.validName(name) else { throw ReaderNotebookError.invalidName }
        let database = try store()
        return try database.transaction {
            let notebook = ReaderNotebook(id: UUID(), name: name, redirect: nil, revision: try .advancing())
            try database.save(notebook, kind: .notebook, id: notebook.id.uuidString)
            return notebook
        }
    }

    func renameNotebook(_ id: UUID, title: String) throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReaderNotebook.validName(name) else { throw ReaderNotebookError.invalidName }
        let database = try store()
        try database.transaction {
            var notebook = try activeNotebook(id, in: database)
            guard !notebook.isDefault else { return }
            if name != notebook.name {
                notebook.name = name
                notebook.revision = try .advancing(after: notebook.revision)
                try database.save(notebook, kind: .notebook, id: id.uuidString)
            }
        }
    }

    func deleteNotebook(_ id: UUID, movingNotesTo destination: UUID) throws {
        guard id != ReaderNotebook.defaultID else { throw ReaderNotebookError.cannotRemoveDefault }
        guard id != destination else { throw ReaderNotebookError.unavailable }
        let database = try store()
        try database.transaction {
            var notebook = try activeNotebook(id, in: database)
            _ = try activeNotebook(destination, in: database)
            notebook.redirect = destination
            notebook.revision = try .advancing(after: notebook.revision)
            try database.save(notebook, kind: .notebook, id: id.uuidString)
        }
    }

    func moveNote(_ noteID: UUID, to notebookID: UUID) throws {
        let database = try store()
        try database.transaction {
            guard try personalNotes().contains(where: { $0.id == noteID }) else { throw ReaderNoteError.unavailable }
            try setNotePlacement(noteID, notebookID: notebookID, in: database)
        }
    }

    private func activeNotebook(_ id: UUID, in database: ReaderDatabase) throws -> ReaderNotebook {
        if id == ReaderNotebook.defaultID { return ReaderNotebook.defaultNotebook }
        guard let notebook = try database.read(.notebook, id: id.uuidString, as: ReaderNotebook.self),
              notebook.redirect == nil else { throw ReaderNotebookError.unavailable }
        return notebook
    }

    private func setNotePlacement(_ noteID: UUID, notebookID: UUID, in database: ReaderDatabase) throws {
        _ = try activeNotebook(notebookID, in: database)
        let id = noteID.uuidString
        let old = try database.read(.notePlacement, id: id, as: ReaderNotePlacement.self)
        guard (old?.notebookID ?? ReaderNotebook.defaultID) != notebookID else { return }
        let placement = ReaderNotePlacement(noteID: noteID, notebookID: notebookID,
                                             revision: try .advancing(after: old?.revision))
        try database.save(placement, kind: .notePlacement, id: id)
    }

    func createNoteTag(_ title: String, attachingTo noteID: UUID? = nil) throws -> ReaderNoteTag {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReaderNotebook.validName(name) else { throw ReaderNoteTagError.invalidName }
        let database = try store()
        return try database.transaction {
            let tag = ReaderNoteTag(id: UUID(), name: name, deleted: false, revision: try .advancing())
            try database.save(tag, kind: .noteTag, id: tag.id.uuidString)
            if let noteID { try setNoteTagLink(tag.id, on: noteID, attached: true, in: database) }
            return tag
        }
    }

    func renameNoteTag(_ id: UUID, title: String) throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ReaderNotebook.validName(name) else { throw ReaderNoteTagError.invalidName }
        let database = try store()
        try database.transaction {
            var tag = try activeNoteTag(id, in: database)
            guard name != tag.name else { return }
            tag.name = name
            tag.revision = try .advancing(after: tag.revision)
            try database.save(tag, kind: .noteTag, id: id.uuidString)
        }
    }

    func deleteNoteTag(_ id: UUID) throws {
        let database = try store()
        try database.transaction {
            var tag = try activeNoteTag(id, in: database)
            tag.deleted = true
            tag.revision = try .advancing(after: tag.revision)
            try database.save(tag, kind: .noteTag, id: id.uuidString)
        }
    }

    func setNoteTag(_ tagID: UUID, on noteID: UUID, attached: Bool) throws {
        let database = try store()
        try database.transaction {
            _ = try activeNoteTag(tagID, in: database)
            try setNoteTagLink(tagID, on: noteID, attached: attached, in: database)
        }
    }

    func setNotePinned(_ noteID: UUID, pinned: Bool) throws {
        let database = try store()
        try database.transaction {
            guard try database.hasActiveNote(noteID) else { throw ReaderNoteError.unavailable }
            let id = noteID.uuidString
            let old = try database.read(.notePin, id: id, as: ReaderNotePin.self)
            guard (old?.pinned ?? false) != pinned else { return }
            let pin = ReaderNotePin(noteID: noteID, pinned: pinned, revision: try .advancing(after: old?.revision))
            try database.save(pin, kind: .notePin, id: id)
        }
    }

    private func activeNoteTag(_ id: UUID, in database: ReaderDatabase) throws -> ReaderNoteTag {
        guard let tag = try database.read(.noteTag, id: id.uuidString, as: ReaderNoteTag.self), !tag.deleted else {
            throw ReaderNoteTagError.unavailable
        }
        return tag
    }

    private func setNoteTagLink(_ tagID: UUID, on noteID: UUID, attached: Bool, in database: ReaderDatabase) throws {
        guard try database.hasActiveNote(noteID) else { throw ReaderNoteError.unavailable }
        let id = ReaderNoteTagLink.recordID(noteID: noteID, tagID: tagID)
        let old = try database.read(.noteTagLink, id: id, as: ReaderNoteTagLink.self)
        guard (old?.attached ?? false) != attached else { return }
        let link = ReaderNoteTagLink(noteID: noteID, tagID: tagID, attached: attached,
                                     revision: try .advancing(after: old?.revision))
        try database.save(link, kind: .noteTagLink, id: id)
    }

    func aiConversation(_ source: ReaderAIConversationSource) throws -> ReaderAIConversationHistory {
        let database = try store()
        return try database.transaction {
            try requireAIConversationSource(source, in: database)
            return try database.aiConversationHistory(for: source)
        }
    }

    func aiConversationGeneration(_ source: ReaderAIConversationSource) throws -> Int {
        try validateAnswerSource(source)
        let database = try store()
        return try database.transaction {
            try requireAIConversationSource(source, in: database)
            return try database.aiConversationGeneration(for: source)
        }
    }

    func saveAIConversationTurn(_ turn: ReaderAIRecordedTurn) throws -> ReaderAIConversationHistory {
        try Task.checkCancellation()
        try validateAnswerSource(turn.source)
        let database = try store()
        return try database.transaction {
            try requireAIConversationSource(turn.source, in: database)
            let history = try database.aiConversationHistory(for: turn.source)
            guard turn.generation == history.generation, turn.parentID.map(history.contains) ?? true else {
                throw ReaderAIConversationError.changed
            }
            if let saved = try database.read(.aiTurn, id: turn.recordID, as: ReaderAIRecordedTurn.self) {
                guard saved == turn else { throw ReaderFailure.invalidCloudData }
                return history
            }
            let payload = try JSONEncoder().encode(turn)
            guard turn.isValid, payload.count <= 256 * 1024 else { throw ReaderAIConversationError.turnTooLarge }
            try database.savePayload(payload, kind: .aiTurn, id: turn.recordID)
            try Task.checkCancellation()
            return try database.aiConversationHistory(for: turn.source)
        }
    }

    func closeAIConversation(_ source: ReaderAIConversationSource, generation: Int) throws -> ReaderAIConversationHistory {
        let database = try store()
        return try database.transaction {
            try requireAIConversationSource(source, in: database)
            let current = try database.aiConversationGeneration(for: source)
            if current == generation {
                let closure = ReaderAIConversationClosure(source: source, generation: generation)
                guard closure.isValid else { throw ReaderAIConversationError.changed }
                try database.save(closure, kind: .aiClosure, id: closure.recordID)
            } else if current < generation {
                throw ReaderAIConversationError.changed
            }
            return try database.aiConversationHistory(for: source)
        }
    }

    private func requireAIConversationSource(_ source: ReaderAIConversationSource, in database: ReaderDatabase) throws {
        guard source.isValid else { throw ReaderFailure.invalidCloudData }
        if let scope = source.bookScope {
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope, book.removedAt == nil, book.allowsPersistentAIHistory,
                  try !database.isClosed(scope) else { throw ReaderFailure.missingBook }
            if book.format == .pdf, book.pdfEncrypted == nil {
                let originals = try root().appending(path: "Books", directoryHint: .isDirectory)
                if Self.isEncryptedPDF(at: Self.fileURL(book, in: originals)) { throw ReaderFailure.missingBook }
            }
        } else if case .note(let id) = source, try !database.hasActiveNote(id, publicOnly: true) {
            throw ReaderAIConversationError.sourceUnavailable
        }
    }

    func noteInbox() throws -> [UUID: ReaderDatabase.InboxItem] {
        try store().noteInbox()
    }

    func setNoteInInbox(_ note: UUID, pending: Bool) throws {
        let database = try store()
        try database.transaction {
            guard let current = try personalNotes().first(where: { $0.id == note }),
                  !current.current.isPrivate else { throw ReaderNoteError.unavailable }
            if try database.noteInbox()[note] != nil {
                try database.setInboxProcessed(!pending, note: note)
            } else if pending {
                try database.registerCapture(UUID(), note: note, origin: .existing)
            }
        }
    }

    struct InboxAction: Codable, Sendable {
        enum Kind: String, Codable, Sendable {
            case literature, permanent, link

            var template: String {
                switch self {
                case .literature: "## 复述\n\n\n## 判断\n\n"
                case .permanent: "## 适用条件\n\n\n## 相关笔记\n\n"
                case .link: ""
                }
            }
        }

        let operation: UUID
        let sourceRevision: UUID
        let excerptID: UUID?
        let kind: Kind
        let title: String
        let body: String
        let targetRevision: UUID?
        var direct: Bool? = nil
    }

    func processInbox(_ action: InboxAction) throws -> ReaderNoteRevision {
        let database = try store()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = Data(SHA256.hash(data: try encoder.encode(action)))
        return try database.transaction {
            let operation = action.operation
            if let target = try database.inboxResult(operation, digest: digest) {
                guard let saved = try database.read(.noteRevision, id: operation.uuidString, as: ReaderNoteRevision.self),
                      saved.noteID == target, try database.notePhase(target) == .active else { throw ReaderNoteError.unavailable }
                return saved
            }
            let notes = try personalNotes()
            func checked(_ revision: UUID) throws -> ReaderNoteRevision {
                guard let note = notes.first(where: { $0.current.id == revision }),
                      note.versions.count == 1, !note.current.isPrivate else { throw ReaderNoteError.versionsChanged }
                return note.current
            }
            let original = try checked(action.sourceRevision)
            let item = try database.noteInbox()[original.noteID]
            guard action.direct == true ? item == nil : item?.processed == false,
                  try !database.hasRecordHistory(.noteRevision, id: operation.uuidString),
                  (action.kind == .link) == (action.targetRevision != nil) else { throw ReaderNoteError.versionsChanged }
            let parent = try action.targetRevision.map(checked)
            guard parent?.noteID != original.noteID else { throw ReaderNoteError.invalidExcerpt }
            let title = parent?.title ?? action.title.trimmingCharacters(in: .whitespacesAndNewlines)
            var bytes: Data
            if let parent {
                if let line = ReaderAIAnswer.unclosedCodeFence(in: parent.markdown) {
                    throw ReaderAIAnswer.InsertionError.openCodeFence(line: line)
                }
                bytes = parent.source
                bytes.append(contentsOf: "\n\n".utf8)
            } else {
                guard !title.isEmpty else { throw ReaderNoteError.unavailable }
                bytes = Data("---\nsynomancer-kind: \(action.kind.rawValue)\n---\n\n".utf8)
                if action.kind == .permanent {
                    let point = title.split(whereSeparator: \.isNewline).joined(separator: " ")
                    bytes.append(contentsOf: "## 观点\n\n\(point)\n\n## 依据\n\n".utf8)
                } else {
                    bytes.append(contentsOf: "## 原文\n\n".utf8)
                }
            }
            let linkStart = bytes.count
            bytes.append(contentsOf: "[[\(original.noteID.uuidString)|来源笔记]]".utf8)
            let link = ReaderNoteLinkBinding(source: linkStart..<bytes.count, targetNoteID: original.noteID, targetBlock: nil)
            var excerpt: ReaderNoteExcerpt?
            if let id = action.excerptID {
                guard let selected = original.excerpts?.first(where: { $0.id == id }),
                      selected.validates(in: original.source) else { throw ReaderNoteError.invalidExcerpt }
                try validateExcerptSource(selected.draft)
                bytes.append(contentsOf: "\n\n".utf8)
                let start = bytes.count
                bytes.append(selected.draft.markdown(comment: ""))
                excerpt = ReaderNoteExcerpt(id: operation, noteBytes: start..<bytes.count, draft: selected.draft,
                                            comment: "", replacement: selected.replacement)
            }
            if !action.body.isEmpty { bytes.append(contentsOf: "\n\n\(action.body)".utf8) }
            if let line = ReaderAIAnswer.unclosedCodeFence(in: String(decoding: bytes, as: UTF8.self)) {
                throw ReaderAIAnswer.InsertionError.openCodeFence(line: line)
            }
            let destination = parent?.noteID ?? operation
            if parent == nil {
                guard !notes.contains(where: { $0.id == destination }),
                      try database.notePhase(destination) == .active else { throw ReaderNoteError.versionsChanged }
            }
            let embeds = try automaticNoteEmbeds(in: bytes, noteID: destination, privateNote: false, database: database)
            let revision = try ReaderNoteRevision(id: operation, noteID: destination,
                                                  parents: parent.map { [$0] } ?? [], title: title, source: bytes,
                                                  excerpt: excerpt, confirming: link, embedding: embeds)
            try Task.checkCancellation()
            try saveNoteRevision(revision, in: database)
            try database.finishInboxItem(original.noteID, target: revision.noteID, operation: operation, digest: digest)
            return revision
        }
    }

    func bindReadingRecord(_ revision: ReaderNoteRevision, to book: ReaderBook) throws -> ReaderNoteRevision {
        _ = try offlineBook(book.generation, partition: partitionRevision)
        let note = try currentSourceNote(noteID: revision.noteID, revisionID: revision.id)
        guard note == revision, !note.isPrivate, ReaderAIAnswer.unclosedCodeFence(in: note.markdown) == nil,
              !note.markdown.split(separator: "\n").contains(where: { $0.hasPrefix("阅读书目 · ") }),
              try personalNotes().first(where: { $0.id == note.noteID })?.versions.count == 1 else {
            throw ReaderNoteError.versionsChanged
        }
        var bytes = note.source
        bytes.append(Data("\n\n阅读书目 · \(book.generation.key)\n".utf8))
        return try savePersonalNote(noteID: note.noteID, revisionID: UUID(), baseID: note.id, title: note.title,
                                    source: bytes, resolving: [note.id])
    }

    func createReadingRecord(_ book: ReaderBook, mode: String, goal: String, chapters: String,
                             question: String) throws -> ReaderNoteRevision {
        let current = try offlineBook(book.generation, partition: partitionRevision)
        guard current.pdfRevisionID == book.pdfRevisionID, current.epubRevisionID == book.epubRevisionID,
              ["基础", "检视", "分析", "主题"].contains(mode),
              ![goal, chapters, question].joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReaderNoteError.versionsChanged
        }
        let title = "\(current.title) · \(mode)阅读"
        let version = current.pdfRevisionID ?? current.epubRevisionID ?? "原版"
        let text = """
        # \(title)

        阅读书目 · \(current.generation.key)

        版本 · \(version)

        ## 阅读目的

        \(goal)

        ## 关键章节

        \(chapters)

        ## 问题与思考

        \(question)
        """
        return try savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                    title: title, source: Data(text.utf8))
    }

    static let stickyLimit = 12
    struct StickyLimitReached: LocalizedError {
        var errorDescription: String? { String(appLocalized: "请先将旧的即时贴转为笔记或删除，再新建即时贴。") }
    }

    static let stickyHeader = "---\nsynomancer-kind: fleeting\n---\n\n"

    static func stickyTitle(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(while: { !$0.isNewline }).prefix(48))
    }

    private func availableStickySlots(in database: ReaderDatabase) throws -> Int {
        var remaining = Self.stickyLimit
        for (id, item) in try database.noteInbox() where item.origin == .fleeting && !item.processed {
            guard try database.notePhase(id) == .active else { continue }
            remaining -= 1
            if remaining == 0 { break }
        }
        return remaining
    }

    // Record the first visit even when the board is full. Never recreate a deleted or converted guide.
    func installStickyGuides(_ guides: [(text: String, color: Int)]) throws -> [UUID: Int] {
        let database = try store()
        let key = "sticky.guides.v1"
        return try database.transaction {
            if let installed = try database.knowledgeState(key, as: [UUID: Int].self) { return installed }
            let slots = try availableStickySlots(in: database)
            var colors = [UUID: Int]()
            for guide in guides.prefix(slots).reversed() {
                let id = UUID()
                let note = try ReaderNoteRevision(id: id, noteID: id, parents: [], title: Self.stickyTitle(guide.text),
                                                  source: Data((Self.stickyHeader + guide.text).utf8))
                try saveNoteRevision(note, in: database)
                try database.registerCapture(id, note: id, origin: .fleeting)
                colors[id] = guide.color
            }
            try database.putKnowledgeState(key, colors)
            return colors
        }
    }

    func createStickyNote() throws -> ReaderNoteRevision {
        try saveThought("", operation: UUID())
    }

    func convertStickyToNote(_ id: UUID) throws -> ReaderNoteRevision {
        let database = try store()
        return try database.transaction {
            guard let item = try database.noteInbox()[id], item.origin == .fleeting, !item.processed,
                  let note = try personalNotes().first(where: { $0.id == id }), !note.current.isPrivate else {
                throw ReaderNoteError.unavailable
            }
            guard note.versions.count == 1 else { throw ReaderNoteError.versionsChanged }
            let base = note.current
            let header = Self.stickyHeader.utf8
            let revision: ReaderNoteRevision
            if base.source.starts(with: header) {
                let markdown = String(decoding: base.source.dropFirst(header.count), as: UTF8.self)
                    .replacingOccurrences(of: #"(?m)^([ \t]*)•(?=[ \t])"#, with: "$1-", options: .regularExpression)
                let body = Data(markdown.utf8)
                let embeds = try automaticNoteEmbeds(in: body, noteID: id, privateNote: false, database: database)
                revision = try ReaderNoteRevision(id: UUID(), noteID: id, parents: [base],
                                                  title: base.title, source: body, embedding: embeds)
                try saveNoteRevision(revision, in: database)
            } else {
                revision = base
            }
            try database.setInboxProcessed(true, note: id)
            return revision
        }
    }

    func captureThought(_ text: String, operation: UUID) throws -> ReaderNoteRevision {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReaderNoteError.unavailable }
        return try saveThought(text, operation: operation)
    }

    private func saveThought(_ text: String, operation: UUID) throws -> ReaderNoteRevision {
        try savePersonalNote(noteID: operation, revisionID: operation, baseID: nil,
                             title: Self.stickyTitle(text), source: Data((Self.stickyHeader + text).utf8), fleeting: true)
    }

    func savePersonalNote(noteID: UUID, revisionID: UUID, baseID: UUID?, title: String, source: Data,
                          resolving expectedHeads: Set<UUID>? = nil, privateNote: Bool = false,
                          aiAnswer: ReaderAINoteAnswerBlock? = nil, notebookID: UUID? = nil,
                          tagID: UUID? = nil, editingBase: ReaderNoteRevision? = nil,
                          fleeting: Bool = false, confirmedResult: Bool = false,
                          knowledgeSources: ReaderKnowledgeQuestion.NoteSources? = nil) throws -> ReaderNoteRevision {
        let database = try store()
        return try database.transaction {
            if fleeting {
                guard noteID == revisionID, baseID == nil, !privateNote else { throw ReaderFailure.invalidCloudData }
            }
            let phase = try database.notePhase(noteID)
            guard baseID != nil || phase == .active else { throw ReaderNoteError.unavailable }
            if let saved = try database.read(.noteRevision, id: revisionID.uuidString, as: ReaderNoteRevision.self) {
                if fleeting, try database.noteInbox()[noteID]?.origin != .fleeting { throw ReaderFailure.invalidCloudData }
                guard saved.noteID == noteID, saved.title == title, saved.source == source,
                      aiAnswer.map({ saved.aiAnswerBlocks?.contains($0) == true }) ?? true
                else { throw ReaderFailure.invalidCloudData }
                return saved
            }
            // Enforce the limit inside the write transaction, after handling retries.
            if fleeting, try availableStickySlots(in: database) == 0 { throw StickyLimitReached() }
            let parents: [ReaderNoteRevision]
            if let expectedHeads, phase != .retired {
                guard let note = try personalNotes().first(where: { $0.id == noteID }),
                      Set(note.versions.map(\.id)) == expectedHeads,
                      let base = note.versions.first(where: { $0.id == baseID }) else {
                    throw ReaderNoteError.versionsChanged
                }
                parents = [base] + note.versions.filter { $0.id != base.id }
            } else if let baseID {
                let base: ReaderNoteRevision
                if let saved = try database.read(.noteRevision, id: baseID.uuidString, as: ReaderNoteRevision.self),
                   saved.noteID == noteID {
                    base = saved
                } else if phase == .retired, let editingBase, editingBase.id == baseID, editingBase.noteID == noteID,
                          try database.read(.noteRevisionRetirement, id: baseID.uuidString, as: ReaderRetiredNoteRevision.self)
                            == ReaderRetiredNoteRevision(editingBase) {
                    // An editor already holding this base can still persist its unsaved draft.
                    try editingBase.validate()
                    base = editingBase
                } else {
                    throw ReaderNoteError.unavailable
                }
                parents = [base]
            } else {
                parents = []
            }
            let associations = phase == .active ? try automaticNoteEmbeds(in: source, noteID: noteID,
                                                                           privateNote: parents.first?.isPrivate ?? privateNote,
                                                                           database: database) : []
            let revision = try ReaderNoteRevision(id: revisionID, noteID: noteID, parents: parents,
                                                  title: title, source: source, privateNote: privateNote, aiAnswer: aiAnswer,
                                                  embedding: associations)
            try saveNoteRevision(revision, in: database)
            if confirmedResult { try database.registerResult(revisionID) }
            if let knowledgeSources, !knowledgeSources.links.isEmpty {
                let key = "citations." + noteID.uuidString
                var sets = try database.knowledgeState(key, as: [ReaderKnowledgeQuestion.NoteSources].self) ?? []
                sets.append(knowledgeSources)
                try database.putKnowledgeState(key, sets)
            }
            if fleeting { try database.registerCapture(revisionID, note: noteID, origin: .fleeting) }
            if parents.isEmpty {
                if let notebookID { try setNotePlacement(noteID, notebookID: notebookID, in: database) }
                if let tagID {
                    _ = try activeNoteTag(tagID, in: database)
                    try setNoteTagLink(tagID, on: noteID, attached: true, in: database)
                }
            }
            return revision
        }
    }

    func confirmPersonalNoteLink(_ binding: ReaderNoteLinkBinding, noteID: UUID, baseID: UUID,
                                 targetRevision: UUID, replacementSource: Data? = nil,
                                 replacingUnavailable previous: ReaderNoteLinkBinding? = nil) throws -> ReaderNoteRevision {
        let database = try store()
        return try database.transaction {
            let notes = try personalNotes()
            guard let note = notes.first(where: { $0.id == noteID }),
                  let base = note.versions.first(where: { $0.id == baseID }),
                  let destination = binding.destination(from: base, notes: notes, notebooks: []),
                  destination.id.revision == targetRevision else { throw ReaderNoteError.versionsChanged }
            let existing = base.wikiLinkBindings?.first { $0.noteBytes == binding.noteBytes }
            if let previous {
                guard replacementSource == nil, note.current.id == baseID, existing == previous,
                      previous.destination(from: base, notes: notes, notebooks: []) == nil else {
                    throw ReaderNoteError.versionsChanged
                }
            } else if replacementSource == nil, let existing {
                guard existing == binding else { throw ReaderNoteError.versionsChanged }
                return base
            }
            let revision = try ReaderNoteRevision(noteID: noteID, parents: [base], title: base.title,
                                                  source: replacementSource ?? base.source, confirming: binding,
                                                  replacingBinding: replacementSource != nil || previous != nil)
            try saveNoteRevision(revision, in: database)
            return revision
        }
    }

    func restorePersonalNoteLinkEdit(noteID: UUID, baseID: UUID, snapshotID: UUID) throws -> ReaderNoteRevision {
        let database = try store()
        return try database.transaction {
            guard let note = try personalNotes().first(where: { $0.id == noteID }),
                  let base = note.versions.first(where: { $0.id == baseID }),
                  let snapshot = try database.read(.noteRevision, id: snapshotID.uuidString, as: ReaderNoteRevision.self),
                  snapshot.noteID == noteID else { throw ReaderNoteError.versionsChanged }
            let revision = try ReaderNoteRevision(noteID: noteID, parents: [base], title: base.title,
                                                  source: snapshot.source, restoringLinkBindingsFrom: snapshot)
            try saveNoteRevision(revision, in: database)
            return revision
        }
    }

    func appendAIAnswer(_ draft: ReaderAINoteDraft, to noteID: UUID, baseID: UUID? = nil,
                        operation: UUID) throws -> (revision: ReaderNoteRevision, appended: Bool) {
        let database = try store()
        return try database.transaction {
            if let saved = try database.read(.noteRevision, id: operation.uuidString, as: ReaderNoteRevision.self) {
                guard saved.noteID == noteID,
                      let block = saved.aiAnswerBlocks?.first(where: { $0.operation == operation }),
                      block == draft.block(operation: operation, noteBytes: block.noteBytes) else {
                    throw ReaderFailure.invalidCloudData
                }
                return (saved, false)
            }
            guard let note = try personalNotes().first(where: { $0.id == noteID }) else { throw ReaderNoteError.unavailable }
            let matching = baseID.flatMap { id in note.versions.first(where: { $0.id == id }) }
            guard let base = matching ?? (note.versions.count == 1 ? note.current : nil) else {
                throw ReaderNoteError.versionsChanged
            }
            let insertion = try draft.answer.appending(to: base.markdown)
            let block = draft.block(operation: operation, noteBytes: insertion.answerBytes)
            let revision = try ReaderNoteRevision(id: operation, noteID: noteID, parents: [base], title: base.title,
                                                  source: Data(insertion.markdown.utf8), aiAnswer: block,
                                                  appendingTo: base)
            try saveNoteRevision(revision, in: database)
            return (revision, true)
        }
    }

    private func saveNoteRevision(_ revision: ReaderNoteRevision, in database: ReaderDatabase) throws {
        try database.savePayload(revision.encodedForStorage(), kind: .noteRevision, id: revision.id.uuidString)
    }

    private func validateExcerptSource(_ draft: ReaderNoteExcerptDraft) throws {
        let captured = try citedBookEdition(for: draft.citation)
        guard !draft.quote.isEmpty else { return }
        let file = try file(forCitation: captured)
        if captured.book.format == .pdf {
            let source = try ReaderCitedPDFSource(file: file, edition: captured)
            _ = try source.resolve(draft.target)
        }
    }

    func saveExcerpt(_ draft: ReaderNoteExcerptDraft, comment: String, to noteID: UUID?, title: String,
                     operation: UUID, notebookID: UUID? = nil, inbox: Bool = false) throws -> ReaderNoteRevision {
        guard !inbox || noteID == nil else { throw ReaderNoteError.invalidExcerpt }
        guard draft.isValid, comment.utf8.count <= 16_384 else { throw ReaderNoteError.invalidExcerpt }
        let database = try store()
        let destination = noteID ?? operation
        return try database.transaction {
            if let saved = try database.read(.noteRevision, id: operation.uuidString, as: ReaderNoteRevision.self) {
                if inbox, try database.noteInbox()[destination]?.origin != .reading { throw ReaderFailure.invalidCloudData }
                guard saved.noteID == destination, noteID != nil || saved.title == title,
                      let excerpt = saved.excerpts?.last, excerpt.id == operation, excerpt.draft == draft,
                      excerpt.comment.utf8.elementsEqual(comment.utf8) else { throw ReaderFailure.invalidCloudData }
                return saved
            }
            try validateExcerptSource(draft)
            let parent: ReaderNoteRevision?
            if let noteID {
                guard let note = try personalNotes().first(where: { $0.id == noteID }) else { throw ReaderNoteError.unavailable }
                guard note.versions.count == 1 else { throw ReaderNoteError.versionsChanged }
                parent = note.current
                if let line = ReaderAIAnswer.unclosedCodeFence(in: note.current.markdown) {
                    throw ReaderAIAnswer.InsertionError.openCodeFence(line: line)
                }
            } else {
                parent = nil
            }
            var bytes = parent?.source ?? Data()
            if !bytes.isEmpty { bytes.append(contentsOf: "\n\n---\n\n".utf8) }
            if inbox, let scope = draft.source.bookScope {
                bytes = Data("---\nsynomancer-kind: reading\nbook-id: \(scope.bookID)\nbook-generation: \(scope.number)\n---\n\n".utf8)
            }
            let start = bytes.count
            bytes.append(draft.markdown(comment: comment))
            let excerpt = ReaderNoteExcerpt(id: operation, noteBytes: start..<bytes.count, draft: draft, comment: comment)
            let revision = try ReaderNoteRevision(id: operation, noteID: destination, parents: parent.map { [$0] } ?? [],
                                                  title: parent?.title ?? title, source: bytes, excerpt: excerpt)
            try saveNoteRevision(revision, in: database)
            if noteID == nil, let notebookID { try setNotePlacement(destination, notebookID: notebookID, in: database) }
            if inbox { try database.registerCapture(operation, note: destination, origin: .reading) }
            return revision
        }
    }

    func githubNotesBinding() throws -> ReaderGitHubBinding? { try store().githubBinding() }

    func setGitHubNotesBinding(_ binding: ReaderGitHubBinding?) throws {
        try store().saveGitHubBinding(binding)
    }

    func gitHubCommits(for noteID: UUID) throws -> [ReaderNoteGitCommit] {
        try store().read(.noteGitCommit, as: ReaderNoteGitCommit.self).filter { $0.noteID == noteID }
    }

    func gitHubFingerprints(for binding: ReaderGitHubBinding) throws -> [UUID: String] {
        let database = try store()
        guard try database.githubBinding() == binding else { throw ReaderGitHubError.changed }
        return try database.gitHubCheckpoint(for: binding.key).mapValues(\.fingerprint)
    }

    func prepareGitHubNotes(_ snapshot: ReaderGitHubNotesClient.Snapshot, binding: ReaderGitHubBinding,
                           canEncrypt: Bool) throws -> ReaderGitHubReconciliation.Plan {
        try ReaderGitHubReconciliation.prepare(snapshot, binding: binding, canEncrypt: canEncrypt, database: store())
    }

    func confirmGitHubNotes(_ publications: [ReaderGitHubNotesClient.Publication], commit: String,
                            binding: ReaderGitHubBinding) throws {
        try ReaderGitHubReconciliation.confirm(publications, commit: commit, binding: binding, database: store())
    }

    func markdownWorkspaceFolder() async throws -> URL? {
        if let root = try await Self.fixedIPadWorkDirectory() {
            return try Self.workSubdirectory("Notes", in: root)
        }
        return try store().markdownFolderBookmark().map(ReaderMarkdownWorkspace.resolve)
    }

    func workDirectory() throws -> URL? {
        guard let root = try storedWorkDirectory() else { return nil }
        if try store().iCloudBookDirectoryBookmark() == nil {
            let access = ReaderImportSource(root)
            defer { withExtendedLifetime(access) {} }
            _ = try Self.prepareSiblingInbox(in: root)
        }
        return root
    }

    private func storedWorkDirectory() throws -> URL? {
        try store().workDirectoryBookmark().map(ReaderMarkdownWorkspace.resolve)
    }

    @MainActor
    static var usesFixedIPadWorkDirectory: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    @MainActor
    static func fixedIPadWorkDirectory() throws -> URL? {
        guard usesFixedIPadWorkDirectory else { return nil }
        return try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true)
    }

    @discardableResult
    func prepareWorkDirectory(at directory: URL) async throws -> Bool {
        let target = directory.resolvingSymlinksInPath().standardizedFileURL
        let changed = try storedWorkDirectory()?.resolvingSymlinksInPath().standardizedFileURL != target
        if changed { try await setWorkDirectory(directory) }

        try Task.checkCancellation()
        let access = ReaderImportSource(directory)
        defer { withExtendedLifetime(access) {} }
        var repaired = false
        for name in ["Notes", "Translations"] {
            let existed = FileManager.default.fileExists(atPath: target.appending(path: name).path)
            _ = try Self.workSubdirectory(name, in: target)
            if !existed { repaired = true }
        }
        let hadInbox = FileManager.default.fileExists(atPath: try Self.siblingInboxURL(in: target).path)
        _ = try Self.prepareSiblingInbox(in: target)
        repaired = repaired || !hadInbox
        return changed || repaired
    }

    func iCloudBookDirectory() throws -> URL? {
        try store().iCloudBookDirectoryBookmark().map(ReaderMarkdownWorkspace.resolve)
    }

    private func bookWorkspace() throws -> URL? {
        try iCloudBookDirectory() ?? storedWorkDirectory()
    }

    func useICloudBookDirectory(in container: URL, account: String? = nil) throws {
        try Task.checkCancellation()
        guard customRoot != nil || (account != nil && account == partition) else { throw ReaderFailure.cloudAccountChanged }
        guard !changingWorkDirectory else { throw ReaderBookFolder.Failure.unavailable }
        let directory = try Self.workSubdirectory("Documents", in: container)
        let books = try Self.workSubdirectory("Books", in: directory)
        let inbox = try Self.workSubdirectory("Inbox", in: directory)
        let database = try store()
        let previousBooks = try database.bookFolderBookmark()
        if (try? iCloudBookDirectory()?.standardizedFileURL) == directory,
           (try? previousBooks.map(ReaderMarkdownWorkspace.resolve)?.standardizedFileURL) == books { return }

        try checkPrimaryLocation(books, siblingInbox: inbox)
        guard try database.pendingMoves().isEmpty else {
            throw ReaderFailure.storage(String(appLocalized: "请先完成书籍移动，再切换工作目录。"))
        }
        // Only copy cataloged originals and revisions from the primary book folder.
        let paths = try database.workBookPaths(at: "")
        if !paths.isEmpty {
            let previousWorkspace = try bookWorkspace().map(ReaderImportSource.init)
            defer { withExtendedLifetime(previousWorkspace) {} }
            let previousInbox = try previousWorkspace.map { try Self.prepareSiblingInbox(in: $0.url) }
            try copyWorkBooks(from: previousBooks, to: books, paths: paths, includeInbox: false,
                              sourceInbox: previousInbox, destinationInbox: inbox)
        }
        try Task.checkCancellation()
        try database.setICloudBookDirectory(ReaderMarkdownWorkspace.makeBookmark(directory),
                                           books: ReaderBookFolder.bookmark(for: books, writable: true))
        bookFolders.removeAll()
    }

    func setWorkDirectory(_ root: URL) async throws {
        guard !changingWorkDirectory else { throw ReaderBookFolder.Failure.unavailable }
        changingWorkDirectory = true
        defer { changingWorkDirectory = false }
        let access = ReaderImportSource(root)
        defer { withExtendedLifetime(access) {} }
        let directory = root.resolvingSymlinksInPath().standardizedFileURL
        let properties = try directory.resourceValues(forKeys: [.isDirectoryKey, .isUbiquitousItemKey])
        guard properties.isDirectory == true,
              !directory.pathComponents.contains("CloudStorage") || properties.isUbiquitousItem == true else {
            throw ReaderFailure.storage(String(appLocalized: "选择本机、外接磁盘或 iCloud Drive 中的可写工作目录。"))
        }

        let partition = partitionRevision
        let database = try store()
        let rootBookmark = try ReaderMarkdownWorkspace.makeBookmark(root)
        let cloudBooks = try database.iCloudBookDirectoryBookmark()
        let localBooks = try Self.workSubdirectory(ReaderBookFolder.homeBooks, in: directory)
        let books = cloudBooks == nil ? localBooks : nil
        let notes = try Self.workSubdirectory("Notes", in: directory)
        let translations = try Self.workSubdirectory("Translations", in: directory)
        let siblingInbox = books == nil ? nil : try Self.prepareSiblingInbox(in: directory)
        if let books { try checkPrimaryLocation(books, siblingInbox: siblingInbox) }

        let previousBooks = try database.bookFolderBookmark()
        let previousNotes = try database.markdownFolderBookmark()
        let translationLocation = try researchLocation()
        let translationStore = try BookTranslationStore(url: translationLocation.url)
        var catalogs = [UUID: BookTranslation.Catalog]()
        #if os(macOS)
        if (try? await translationStore.workspace()) == nil {
            for job in try await translationStore.history() {
                try Task.checkCancellation()
                if let source = try? await TranslationSource.open(job.config.book, generation: job.config.generation, scope: partition, library: self),
                   source.document.key == job.config.revision {
                    catalogs[job.id] = try? await source.catalog()
                }
            }
        }
        #endif
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }

        let categories = try database.categoryLocations()
        var primaryPaths: Set<String>?
        if let books {
            let paths = try database.workBookPaths(at: "")
            guard try database.pendingMoves().isEmpty else {
                throw ReaderFailure.storage(String(appLocalized: "请先完成书籍移动，再切换工作目录。"))
            }
            let previousWorkspace = try storedWorkDirectory().map(ReaderImportSource.init)
            defer { withExtendedLifetime(previousWorkspace) {} }
            let previousInbox = try previousWorkspace.map { try Self.prepareSiblingInbox(in: $0.url) }
            try copyWorkBooks(from: previousBooks, to: books, paths: paths, includeInbox: database.inboxEnabled(),
                              sourceInbox: previousInbox, destinationInbox: siblingInbox)
            primaryPaths = paths
        }
        var categoryBookmarks = [String: Data]()
        var categoryPaths = [String: Set<String>]()
        let writableCategories = books == nil ? [] : categories.filter { $0.writable && !$0.isExternalSource }
        if !writableCategories.isEmpty {
            let categoryRoot = try Self.workSubdirectory("Book Categories", in: directory)
            for category in writableCategories {
                let destination = try Self.workSubdirectory(category.id, in: categoryRoot)
                let paths = try database.workBookPaths(at: category.id)
                categoryPaths[category.id] = paths
                if !paths.isEmpty {
                    try copyWorkBooks(from: category.bookmark, to: destination, paths: paths, includeInbox: false)
                }
                categoryBookmarks[category.id] = try ReaderBookFolder.bookmark(for: destination, writable: true)
            }
        }
        if let previousNotes {
            let old = try ReaderMarkdownWorkspace.resolve(previousNotes)
            if old.resolvingSymlinksInPath().standardizedFileURL.path != notes.path {
                let lease = ReaderImportSource(old)
                defer { withExtendedLifetime(lease) {} }
                for file in try FileManager.default.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)
                    where file.pathExtension.lowercased() == "md" || file.lastPathComponent == ".synomancer-git.json" {
                    try Self.copyWorkItem(file, to: notes.appending(path: file.lastPathComponent))
                }
            }
        }
        let booksBookmark = try books.map { books in
            try ReaderBookFolder.withInbox(in: books, siblingInbox: siblingInbox) { _ in }
            return try ReaderBookFolder.bookmark(for: books, writable: true)
        }
        let notesBookmark = try ReaderMarkdownWorkspace.makeBookmark(notes)
        let translationsBookmark = try ReaderMarkdownWorkspace.makeBookmark(translations)
        let translationDatabase = try AgentRunDatabase(url: translationLocation.url)
        _ = try BookTranslationStore.migrate(in: translationDatabase, to: translations, bookmark: translationsBookmark,
                                             catalogs: catalogs, copyExisting: Self.copyWorkItem) {
            try database.setWorkDirectory(rootBookmark, books: booksBookmark, notes: notesBookmark,
                                          categories: categoryBookmarks, preserveNoteFiles: previousNotes != nil) {
                guard try database.bookFolderBookmark() == previousBooks,
                      try database.markdownFolderBookmark() == previousNotes,
                      try database.iCloudBookDirectoryBookmark() == cloudBooks,
                      try primaryPaths.map({ try database.workBookPaths(at: "") == $0 && database.pendingMoves().isEmpty }) ?? true,
                      try database.categoryLocations() == categories,
                      try categoryPaths.allSatisfy({ try database.workBookPaths(at: $0.key) == $0.value }) else {
                    throw ReaderFailure.storage(String(appLocalized: "工作目录内容在切换期间发生变化，请重试。"))
                }
            }
        }
        bookFolders.removeAll()
    }

    private func copyWorkBooks(from bookmark: Data?, to books: URL, paths: Set<String>, includeInbox: Bool,
                               sourceInbox: URL? = nil, destinationInbox: URL? = nil) throws {
        guard let bookmark else { return }
        let old = try ReaderMarkdownWorkspace.resolve(bookmark)
        guard old.resolvingSymlinksInPath().standardizedFileURL.path != books.path else { return }
        let lease = ReaderImportSource(old)
        defer { withExtendedLifetime(lease) {} }
        for path in paths.sorted() {
            let source = try ReaderBookFolder.file(path, in: old, siblingInbox: sourceInbox)
            let destination = try ReaderBookFolder.file(path, in: books, siblingInbox: destinationInbox)
            try Self.copyWorkItem(source, to: destination)
        }
        if includeInbox {
            let inbox = try ReaderBookFolder.file("Inbox", in: old, siblingInbox: sourceInbox)
            if FileManager.default.fileExists(atPath: inbox.path) {
                let target = try ReaderBookFolder.file("Inbox", in: books, siblingInbox: destinationInbox)
                try Self.copyWorkItem(inbox, to: target)
            }
        }
    }

    private static func inboxName(in root: URL) -> String {
        #if os(iOS)
        // Documents/Inbox belongs to the system's Open In workflow. A clean
        // install cannot create it or use it as a writable library directory.
        if root.resolvingSymlinksInPath().standardizedFileURL.path == URL.documentsDirectory.resolvingSymlinksInPath().standardizedFileURL.path {
            return "Inbox.localized"
        }
        #endif
        return "Inbox"
    }

    private static func siblingInboxURL(in root: URL) throws -> URL {
        #if os(iOS)
        if MyFilesBookInbox.usesProvider(for: root) { return try MyFilesBookInbox.directory() }
        #endif
        return root.appending(path: inboxName(in: root), directoryHint: .isDirectory)
    }

    static func prepareSiblingInbox(in root: URL) throws -> URL {
        #if os(iOS)
        if MyFilesBookInbox.usesProvider(for: root) {
            return try prepareProviderInbox(in: root)
        }
        #endif
        return try prepareWorkspaceInbox(in: root)
    }

    #if os(iOS)
    private static func prepareProviderInbox(in root: URL) throws -> URL {
        let manager = FileManager.default
        let destination = try MyFilesBookInbox.directory()
        let previousName = inboxName(in: root)
        let previous = root.appending(path: previousName, directoryHint: .isDirectory)
        let old = root.appending(path: "Books/Inbox", directoryHint: .isDirectory)
        func hasDirectory(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        let hasLegacyInbox = manager.fileExists(atPath: previous.path) || manager.fileExists(atPath: old.path)
        if !hasLegacyInbox {
            if !hasDirectory(destination) { try manager.createDirectory(at: destination, withIntermediateDirectories: true) }
            guard hasDirectory(destination) else { throw ReaderBookFolder.Failure.unavailable }
            return destination
        }

        _ = try prepareWorkspaceInbox(in: root)
        var error: NSError?
        var result: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: root, options: .forMerging,
                                       writingItemAt: destination.deletingLastPathComponent(), options: .forMerging,
                                       error: &error) { workspace, shared in
            result = Result {
                let source = try ReaderBookFolder.file(previousName, in: workspace)
                guard hasDirectory(source) else {
                    if hasDirectory(destination), !manager.fileExists(atPath: source.path) { return }
                    throw ReaderBookFolder.Failure.unavailable
                }
                let final = shared.appending(path: destination.lastPathComponent, directoryHint: .isDirectory)
                if manager.fileExists(atPath: final.path) {
                    guard hasDirectory(final) else { throw ReaderBookFolder.Failure.unavailable }
                    try copyWorkItem(source, to: final, coordinateFiles: false)
                } else {
                    let stage = shared.appending(path: ".Inbox-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
                    defer { try? manager.removeItem(at: stage) }
                    try copyWorkItem(source, to: stage, coordinateFiles: false)
                    try manager.moveItem(at: stage, to: final)
                }
                // Retain a recovery copy outside the active intake path.
                if rmdir(source.path) != 0 {
                    guard errno == ENOTEMPTY || errno == EEXIST else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    try manager.moveItem(at: source, to: workspace.appending(path: ".Inbox-before-provider-\(UUID().uuidString)"))
                }
            }
        }
        if let error { throw error }
        guard let result else { throw ReaderBookFolder.Failure.unavailable }
        try result.get()
        return destination
    }
    #endif

    private static func prepareWorkspaceInbox(in root: URL) throws -> URL {
        let name = inboxName(in: root)
        let inbox = try ReaderBookFolder.file(name, in: root)
        let old = try ReaderBookFolder.file("Books/Inbox", in: root)
        let manager = FileManager.default
        if !manager.fileExists(atPath: old.path),
           (try? inbox.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return inbox }

        var error: NSError?
        var result: Result<URL, Error>?
        NSFileCoordinator().coordinate(writingItemAt: root, options: .forMerging, error: &error) { workspace in
            result = Result {
                let legacy = try ReaderBookFolder.file("Books/Inbox", in: workspace)
                let target = try ReaderBookFolder.file(name, in: workspace)
                guard manager.fileExists(atPath: legacy.path) else {
                    return try workSubdirectory(name, in: workspace)
                }
                guard try legacy.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    throw ReaderBookFolder.Failure.unavailable
                }
                if !manager.fileExists(atPath: target.path) {
                    guard renamex_np(legacy.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                } else {
                    _ = try workSubdirectory(name, in: workspace)
                    if rmdir(legacy.path) != 0 {
                        guard errno == ENOTEMPTY || errno == EEXIST else {
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        try copyWorkItem(legacy, to: target, coordinateFiles: false)
                        // Keep the original as a hidden recovery copy after merging two populated inboxes.
                        try manager.moveItem(at: legacy, to: legacy.deletingLastPathComponent()
                            .appending(path: ".Inbox-before-relocation-\(UUID().uuidString)"))
                    }
                }
                return target
            }
        }
        if let error { throw error }
        guard let result else { throw ReaderBookFolder.Failure.unavailable }
        return try result.get()
    }

    private static func workSubdirectory(_ name: String, in root: URL) throws -> URL {
        let child = try ReaderBookFolder.file(name, in: root)
        if FileManager.default.fileExists(atPath: child.path) {
            guard try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw ReaderBookFolder.Failure.unavailable
            }
        } else {
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        }
        return child.standardizedFileURL
    }

    private static func copyWorkItem(_ source: URL, to destination: URL) throws {
        try copyWorkItem(source, to: destination, coordinateFiles: true)
    }

    private static func copyWorkItem(_ source: URL, to destination: URL, coordinateFiles: Bool) throws {
        try Task.checkCancellation()
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        let kind = try source.resourceValues(forKeys: keys)
        guard kind.isSymbolicLink != true, kind.isDirectory == true || kind.isRegularFile == true else {
            throw ReaderBookFolder.Failure.fileUnavailable
        }
        if kind.isDirectory == true {
            let sourcePath = source.resolvingSymlinksInPath().pathComponents
            guard !destination.resolvingSymlinksInPath().pathComponents.starts(with: sourcePath) else {
                throw ReaderFailure.storage(String(appLocalized: "新旧工作目录相互嵌套，请选择其他目录。"))
            }
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            guard try destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                throw ReaderBookFolder.Failure.fileUnavailable
            }
            for entry in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys)) {
                try copyWorkItem(entry, to: destination.appending(path: entry.lastPathComponent), coordinateFiles: coordinateFiles)
            }
            return
        }

        if coordinateFiles {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            var error: NSError?
            var result: Result<Void, Error>?
            NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges,
                                           writingItemAt: destination, options: [], error: &error) { read, write in
                result = Result { try copyWorkFile(read, to: write) }
            }
            if let error { throw error }
            guard let result else { throw ReaderBookFolder.Failure.unavailable }
            try result.get()
        } else {
            try copyWorkFile(source, to: destination)
        }
    }

    private static func copyWorkFile(_ source: URL, to destination: URL) throws {
        try Task.checkCancellation()
        let manager = FileManager.default
        try ReaderBookFolder.validateFile(source)
        if manager.fileExists(atPath: destination.path) {
            let target = try destination.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard target.isRegularFile == true, target.isSymbolicLink != true,
                  manager.contentsEqual(atPath: source.path, andPath: destination.path) else {
                throw ReaderFailure.storage(String(appLocalized: "目标已有不同内容的同名文件：\(destination.lastPathComponent)"))
            }
            return
        }
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appending(path: ".work-copy-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: source, to: temporary)
        guard manager.contentsEqual(atPath: source.path, andPath: temporary.path) else {
            throw ReaderBookFolder.Failure.fileChanged
        }
        try manager.moveItem(at: temporary, to: destination)
    }

    private func publicationRecords() throws -> URL {
        try root().appending(path: "PublicationReceipts", directoryHint: .isDirectory)
    }

    @discardableResult
    func recoverPublications() throws -> Int {
        let directory = try publicationRecords()
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        var locations = try importLocations()
        if let home = try? homeBookImportLocation() { locations.append(home) }
        if let inbox = try? localBookInboxLocation(), inbox.id == ReaderBookFolder.localInbox { locations.insert(inbox, at: 0) }
        var remaining = 0
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
            try Task.checkCancellation()
            do {
                try ReaderBookFolder.validateFile(url)
                let record = try JSONDecoder().decode(ReaderBookFolder.Publication.self, from: Data(contentsOf: url))
                guard let location = locations.first(where: {
                    let directory = $0.id == ReaderBookFolder.home ? $0.destination : $0.url
                    return directory?.standardizedFileURL.path == record.folder && $0.writable
                }),
                      let folder = try linkedBookFolder(location.id), folder.bookmark == location.bookmark,
                      let directory = location.id == ReaderBookFolder.home ? location.destination : folder.access.url,
                      try record.recover(in: directory, siblingInbox: folder.siblingInbox, verify: {
                          try Self.hashBookStream($0, copyingTo: nil, checkCancellation: { try Task.checkCancellation() })
                      }) else { remaining += 1; continue }
                try FileManager.default.removeItem(at: url)
            } catch is CancellationError { throw CancellationError() }
            catch { remaining += 1 }
        }
        return remaining
    }

    private func publishBook(_ file: URL, to folder: FolderAccess, name: String, format: ReaderFormat,
                             fingerprint: String, size: Int64, operation: UUID,
                             plan: (String) throws -> Void) throws -> String {
        let home = folder.location == ReaderBookFolder.home
        let directory = home ? try Self.workSubdirectory(ReaderBookFolder.homeBooks, in: folder.access.url) : folder.access.url
        let prefix = home ? ReaderBookFolder.homeBooks + "/" : ""
        let path = try publishInbox(file, in: directory, useInbox: ReaderBookFolder.isInboxLocation(folder.location), siblingInbox: folder.siblingInbox,
                                    name: name, format: format, fingerprint: fingerprint, size: size, operation: operation) {
            try plan(prefix + $0)
        }
        return prefix + path
    }

    private func publishInbox(_ file: URL, in folder: URL, useInbox: Bool, revisions: Bool = false, siblingInbox: URL? = nil, name: String, format: ReaderFormat,
                                     fingerprint: String, size: Int64, operation: UUID,
                                     accepts: (String) -> Bool = { _ in true }, plan: (String) throws -> Void) throws -> String {
        let records = try publicationRecords()
        let base = (name as NSString).deletingPathExtension
        let stem = base.isEmpty || base.hasPrefix(".") || base.contains("/") || base.utf8.count > 170
            ? "Book-" + fingerprint.prefix(16) : base
        let prefix = revisions ? ReaderBookFolder.revisionFolder + "/" : (useInbox ? "Inbox/" : "")
        return try ReaderBookFolder.withInbox(in: folder, useInbox: useInbox, revisions: revisions, siblingInbox: siblingInbox) { directory in
            func matches(_ leaf: String) throws -> Bool {
                let fd = openat(directory, leaf, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                guard fd >= 0 else { return false }
                let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? input.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else { return false }
                return try Self.hashBookStream(input, copyingTo: nil, checkCancellation: { try Task.checkCancellation() }) == (fingerprint, size)
            }
            let candidates = [String(stem), "\(stem)-\(fingerprint.prefix(12))", "\(stem)-\(operation)"]
                .map { $0 + "." + format.rawValue }
                .filter { accepts(prefix + $0) }
            for leaf in candidates where try matches(leaf) {
                try plan(prefix + leaf)
                return prefix + leaf
            }
            let stage = ".import-\(operation)-\(UUID())"
            let descriptor = openat(directory, stage, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            func owned() -> Bool {
                var info = stat()
                var named = stat()
                return fstat(descriptor, &info) == 0 && fstatat(directory, stage, &named, AT_SYMLINK_NOFOLLOW) == 0 &&
                    info.st_dev == named.st_dev && info.st_ino == named.st_ino && info.st_nlink == 1
            }
            var receipt: URL?
            defer {
                if owned() { _ = unlinkat(directory, stage, 0) }
                try? output.close()
                var info = stat()
                if let receipt, fstatat(directory, stage, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                    try? FileManager.default.removeItem(at: receipt)
                }
            }
            let stageURL = try ReaderBookFolder.file(prefix + stage, in: folder, siblingInbox: siblingInbox)
            let stamp = try ReaderBookFolder.FileIdentity(stageURL)
            guard owned() else { throw ReaderBookFolder.Failure.fileChanged }
            // Providers without advisory locks keep the regular publication path but never auto-delete on restart.
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                receipt = try ReaderBookFolder.Publication(folder: folder.standardizedFileURL.path, prefix: prefix,
                    name: stage, identity: stamp, fingerprint: fingerprint, bytes: size).save(in: records)
            }
            guard try Self.hashBookFile(file, copyingTo: output) == (fingerprint, size) else { throw ReaderBookFolder.Failure.fileChanged }
            try output.synchronize()
            guard try matches(stage) else { throw ReaderBookFolder.Failure.fileChanged }
            for leaf in candidates {
                try Task.checkCancellation()
                guard owned() else { throw ReaderBookFolder.Failure.fileChanged }
                try plan(prefix + leaf)
                if renameatx_np(directory, stage, directory, leaf, UInt32(RENAME_EXCL)) == 0 { return prefix + leaf }
                let code = errno
                guard code == EEXIST || code == ENOTEMPTY else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                if try matches(leaf) { return prefix + leaf }
            }
            throw ReaderBookFolder.Failure.unavailable
        }
    }

    struct ShelfReview: Sendable {
        struct Entry: Identifiable, Sendable, Equatable {
            let scope: ReaderBookGeneration
            let title: String
            let path: String
            let state: ReaderBookFolder.Availability.State
            let identity: ReaderBookFolder.FileIdentity?
            var id: String { scope.key }
        }

        let partition: UUID
        let previous: Data
        let bookmark: Data
        let root: URL
        let writable: Bool
        let entries: [Entry]
        let sameRoot: Bool
        var verified: Int { entries.filter { $0.state == .verified }.count }
        var canConfirm: Bool { sameRoot || entries.isEmpty || verified > 0 }
    }

    // An expired security scope must still expose the renewal action.
    func hasReadOnlyShelf() throws -> Bool {
        let database = try store()
        return try !database.inboxEnabled() && database.bookFolderBookmark() != nil
    }

    private func shelfPaths() throws -> [String: ReaderBookGeneration] {
        try store().bookFolderOwners().filter { !$0.key.hasPrefix("/") }
    }

    private func checkShelf(_ review: ShelfReview) throws {
        try Task.checkCancellation()
        guard review.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard try hasReadOnlyShelf(), try store().bookFolderBookmark() == review.previous,
              try shelfPaths() == Dictionary(uniqueKeysWithValues: review.entries.map { ($0.path, $0.scope) }),
              try ReaderMarkdownWorkspace.resolve(review.bookmark).standardizedFileURL == review.root else {
            throw ReaderBookFolder.Failure.unavailable
        }
        try checkPrimaryLocation(review.root)
        for entry in review.entries where entry.state == .verified {
            try Task.checkCancellation()
            let file = try ReaderBookFolder.file(entry.path, in: review.root)
            guard try ReaderBookFolder.FileIdentity(file) == entry.identity else { throw ReaderBookFolder.Failure.fileChanged }
        }
    }

    func previewShelfRenewal(_ folder: URL, writable: Bool) async throws -> ShelfReview {
        let access = ReaderImportSource(folder)
        defer { withExtendedLifetime(access) {} }
        let bookmark = try ReaderBookFolder.bookmark(for: folder, writable: writable)
        return try await inspectShelf(bookmark, writable: writable)
    }

    private func inspectShelf(_ bookmark: Data, writable: Bool) async throws -> ShelfReview {
        let partition = partitionRevision
        let database = try store()
        guard try hasReadOnlyShelf(), let previous = try database.bookFolderBookmark() else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let root = try ReaderMarkdownWorkspace.resolve(bookmark).standardizedFileURL
        let access = ReaderImportSource(root)
        defer { withExtendedLifetime(access) {} }
        try checkPrimaryLocation(root)
        guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let old = try? ReaderMarkdownWorkspace.resolve(previous)
        let sameRoot = old?.standardizedFileURL.path == root.path
        if !sameRoot, let old, FileManager.default.fileExists(atPath: old.path) {
            throw ReaderFailure.storage("请选择原只读书架的根目录。更换书架前，请先在书籍目录中断开旧书架。")
        }
        let paths = try shelfPaths()
        var entries = [ShelfReview.Entry]()
        for (path, scope) in paths.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            guard let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  book.generation == scope else { throw ReaderFailure.missingBook }
            var state: Availability.State = .changed
            var stamp: ReaderBookFolder.FileIdentity?
            if let url = try? ReaderBookFolder.file(path, in: root) {
                let expected = ExpectedFile(revision: nil, identity: .init(book), format: book.format,
                                            managed: url, reference: nil, cloud: false)
                let before = try? ReaderBookFolder.FileIdentity(url)
                state = try await verifyCandidate(url, expected: expected, access: access)
                if state == .verified {
                    guard let before, try ReaderBookFolder.FileIdentity(url) == before else {
                        throw ReaderBookFolder.Failure.fileChanged
                    }
                    stamp = before
                }
            }
            entries.append(.init(scope: scope, title: book.title, path: path, state: state, identity: stamp))
        }
        let review = ShelfReview(partition: partition, previous: previous, bookmark: bookmark, root: root,
                                 writable: writable, entries: entries, sameRoot: sameRoot)
        try checkShelf(review)
        return review
    }

    func renewShelf(_ review: ShelfReview) async throws {
        guard review.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard review.canConfirm else { throw ReaderBookFolder.Failure.unavailable }
        let access = ReaderImportSource(review.root)
        defer { withExtendedLifetime(access) {} }
        try checkShelf(review)
        let current = try await inspectShelf(review.bookmark, writable: review.writable)
        guard current.entries == review.entries, current.root == review.root, current.canConfirm else {
            throw ReaderBookFolder.Failure.fileChanged
        }
        try checkShelf(review)
        if review.writable { try ReaderBookFolder.withInbox(in: review.root) { _ in } }
        let database = try store()
        try database.transaction {
            try checkShelf(review)
            try database.renewShelfBookmark(review.bookmark, writable: review.writable)
        }
        discardFolderPreviews(location: "")
    }

    private func checkPrimaryLocation(_ folder: URL, siblingInbox: URL? = nil) throws {
        for category in try store().categoryLocations() {
            if let url = try? ReaderMarkdownWorkspace.resolve(category.bookmark), ReaderBookFolder.conflictsWithInbox(url, primary: folder, siblingInbox: siblingInbox) {
                throw ReaderFailure.storage("此目录已用作分类存储位置。")
            }
        }
    }

    func linkBookFolder(_ folder: URL, writable: Bool = false) throws {
        let database = try store()
        try checkPrimaryLocation(folder)
        if try hasReadOnlyShelf(), try !shelfPaths().isEmpty {
            throw ReaderFailure.storage("请先核验只读书架并重新授权，或在书籍目录中断开旧书架。")
        }
        let previous = try database.bookFolderBookmark().flatMap { try? ReaderMarkdownWorkspace.resolve($0) }
        let sameFolder = previous?.standardizedFileURL.path == folder.standardizedFileURL.path
        let access = ReaderImportSource(folder)
        defer { withExtendedLifetime(access) {} }
        let bookmark = try ReaderBookFolder.bookmark(for: folder, writable: writable)
        if writable { try ReaderBookFolder.withInbox(in: folder) { _ in } }
        try database.setBookFolderBookmark(bookmark, keepFiles: sameFolder, writable: writable)
        discardFolderPreviews(location: "")
    }

    func bookFolderLocation() throws -> URL? {
        guard let folder = try linkedBookFolder() else { return nil }
        if let inbox = folder.siblingInbox { return inbox }
        if try store().inboxEnabled() { return folder.access.url.appending(path: "Inbox") }
        return folder.access.url
    }

    func unlinkBookFolder() throws {
        try store().setBookFolderBookmark(nil, keepFiles: false)
        discardFolderPreviews(location: "")
    }

    private func revisionReference(_ id: String, scope: ReaderBookGeneration) throws -> ReaderBookFolder.Reference? {
        let database = try store()
        if let ref = try database.locatedRevision(id, scope: scope) { return ref }
        guard let state = try database.migration(scope), state.completed,
              let path = state.revisions[id] else { return nil }
        return .init(state.category, path)
    }

    private typealias Availability = ReaderBookFolder.Availability

    private struct ExpectedFile {
        let revision: String?
        let identity: ReaderFileIdentity
        let format: ReaderFormat
        let managed: URL
        let reference: ReaderBookFolder.Reference?
        let cloud: Bool
        var folderBacked = false
    }

    private func expectedFile(_ book: ReaderBook, revision: Bool, includeCloud: Bool = true) throws -> ExpectedFile? {
        let database = try store()
        let uploaded = includeCloud ? try database.uploadedReadingFiles() : nil
        let scope = book.generation
        if !revision {
            let managed = Self.fileURL(book, in: try root().appending(path: "Books", directoryHint: .isDirectory))
            let archived = book.supersededByPDFOriginal != nil
            let useArchive = archived && (FileManager.default.isReadableFile(atPath: managed.path) ||
                                          uploaded?.books.contains(book.id) == true)
            let ref = try useArchive ? nil : database.bookFolderPath(for: scope).map { try ReaderBookFolder.Reference(key: $0) }
            let identity = try archived ? ReaderFileIdentity(book) : activePDFWriteback(book)?.output ?? .init(book)
            return .init(revision: nil, identity: identity, format: book.format, managed: managed,
                         reference: ref, cloud: book.originalFileUploaded != false && uploaded?.books.contains(book.id) == true)
        }
        guard let id = book.pdfRevisionID ?? book.epubRevisionID else { return nil }
        let ref = try revisionReference(id, scope: scope)
        if book.pdfRevisionID != nil, let pdf = try pdfRevision(id, for: book.id) {
            return .init(revision: id, identity: pdf.file, format: .pdf, managed: try revisionFile(for: pdf.file),
                         reference: ref, cloud: pdf.folderBacked != true && uploaded?.revisions.contains(id) == true,
                         folderBacked: pdf.folderBacked == true)
        }
        if let edition = try derivedEPUB(id, for: scope) {
            return .init(revision: id, identity: edition.file, format: .epub, managed: try derivedFile(edition.file),
                         reference: ref, cloud: edition.folderBacked != true && uploaded?.revisions.contains(id) == true,
                         folderBacked: edition.folderBacked == true)
        }
        return nil
    }

    private func sourceURL(_ file: ExpectedFile) throws -> (URL, ReaderImportSource?) {
        guard let ref = file.reference else { return (file.managed, nil) }
        guard let folder = try linkedBookFolder(ref.location) else { throw ReaderBookFolder.Failure.unavailable }
        return (try folder.file(ref.path), folder.access)
    }

    private func editionFiles(_ book: ReaderBook) throws -> [ExpectedFile] {
        guard let original = try expectedFile(book, revision: false, includeCloud: false) else {
            throw ReaderFailure.missingBook
        }
        guard book.pdfRevisionID != nil || book.epubRevisionID != nil else { return [original] }
        guard let revision = try expectedFile(book, revision: true, includeCloud: false) else {
            throw ReaderFailure.missingBook
        }
        return [original, revision]
    }

    // Recheck on the consuming actor even if no library window is currently open.
    private func validateFolderEdition(_ book: ReaderBook, fingerprint: String? = nil) throws {
        guard directSource == nil else { return }
        let scope = book.generation
        let selected = book.pdfRevisionID ?? book.epubRevisionID
        guard try book.originalFileUploaded == false || store().bookFolderPath(for: scope) != nil ||
                selected.flatMap({ try revisionReference($0, scope: scope) }) != nil else { return }
        let files = try editionFiles(book)
        if let fingerprint, files.last?.identity.fingerprint != fingerprint { throw ReaderFailure.pdfRevisionChanged }
        for file in files {
            let (url, _) = try sourceURL(file)
            try verifyForReading(url, file.identity)
        }
    }

    private func validateIndexedSource(_ document: ReaderSearchDocument) throws {
        guard let book = try store().read(.book, id: document.bookID, as: ReaderBook.self) else { return }
        guard book.generation.number == document.generation, book.removedAt == nil else { throw ReaderFailure.missingBook }
        try validateFolderEdition(book, fingerprint: document.fingerprint)
    }

    private func validateAnswerSource(_ source: ReaderAIConversationSource) throws {
        guard case .book(let scope, let revision) = source else { return }
        let book = try offlineBook(scope, partition: partitionRevision)
        guard (book.pdfRevisionID ?? book.epubRevisionID)?.lowercased() == revision else {
            throw ReaderAIConversationError.changed
        }
        try validateFolderEdition(book)
    }

    func watchedFolders() throws -> [ReaderImportSource] {
        let ids = [""] + (try store().categoryLocations().map(\.id))
        return ids.compactMap { try? linkedBookFolder($0)?.access }
    }

    func hasExternalUpdate(_ book: ReaderBook) async throws -> Bool {
        guard let file = try expectedFile(book, revision: false, includeCloud: false),
              file.reference != nil else { return false }
        let partition = partitionRevision
        try checkTarget(book, partition: partition)
        let (url, access) = try sourceURL(file)
        if ReaderBookFolder.placeholder(url) {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            let state = try await verifyCandidate(url, expected: file, access: access, materialize: true)
            try checkTarget(book, partition: partition)
            return state == .changed
        }
        return try await monitoredFileState(book, relocate: false) == .changed
    }

    func monitoredFileState(_ book: ReaderBook, relocate: Bool) async throws -> ReaderBookFolder.Availability.State {
        let partition = partitionRevision
        try checkTarget(book, partition: partition)
        let files = try editionFiles(book)
        for file in files {
            try Task.checkCancellation()
            var state: Availability.State
            do {
                let (url, access) = try sourceURL(file)
                if ReaderBookFolder.placeholder(url) {
                    return .download
                }
                let stamp = try VerifiedFile(url, file.identity)
                if isVerified(url, stamp) { continue }
                if mismatchedFiles[url] == stamp { throw ReaderBookFolder.Failure.fileChanged }
                state = try await verifyCandidate(url, expected: file, access: access)
                try checkTarget(book, partition: partition)
                guard let current = try expectedFile(book, revision: file.revision != nil, includeCloud: false),
                      current.identity == file.identity, current.reference?.key == file.reference?.key,
                      try sourceURL(current).0 == url,
                      try VerifiedFile(url, file.identity) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
                if state == .verified { rememberVerification(url, stamp) }
                mismatchedFiles[url] = state == .changed ? stamp : nil
            } catch is CancellationError { throw CancellationError() }
            catch ReaderBookFolder.Failure.fileChanged { state = .changed }
            catch ReaderBookFolder.Failure.fileUnavailable { state = .missing }
            catch ReaderBookFolder.Failure.unavailable { state = .permission }
            if state == .verified { continue }
            // A sibling backup matching the old hash must not silently take over
            // a changed original. Explicit search still allows recovery.
            if relocate, file.reference != nil || file.folderBacked,
               state == .missing || (file.revision != nil && state == .changed) {
                let report = try await fileAvailability(book.generation, search: file.reference != nil)
                return report.original.state == .verified ? report.revision?.state ?? .verified : report.original.state
            }
            return state
        }
        return .verified
    }

    func hasCloudAsset(_ book: ReaderBook, revision: Bool) throws -> Bool {
        try expectedFile(book, revision: revision)?.cloud == true
    }

    private func checkTarget(_ book: ReaderBook, partition: UUID) throws {
        let current = try offlineBook(book.generation, partition: partition)
        guard current.pdfRevisionID == book.pdfRevisionID, current.epubRevisionID == book.epubRevisionID else {
            throw ReaderFailure.pdfRevisionChanged
        }
    }

    private enum VerificationCache { case bypass, reuse, refresh }

    private func verifyCandidate(_ url: URL, expected: ExpectedFile, access: ReaderImportSource?,
                                 materialize: Bool = false, cache: VerificationCache = .bypass) async throws -> Availability.State {
        let source = ReaderImportSource(url, folderAccess: access)
        do {
            if !materialize && ReaderBookFolder.placeholder(url) {
                return .download
            }
            try Task.checkCancellation()
            let identity = expected.identity
            let partition = partitionRevision
            let stamp = cache == .bypass ? nil : try? VerifiedFile(url, identity)
            if cache == .reuse, let stamp, isVerified(url, stamp) { return .verified }
            if cache != .bypass { verifiedFiles[url] = nil }
            if cache == .refresh { try? database?.saveVerificationStamp(nil, for: url.path) }

            var attributes = stat()
            if lstat(url.path, &attributes) != 0 && errno == ENOENT { return .missing }
            let state = try await source.coordinatedRead { file, check in
                let before = try ReaderBookFolder.FileIdentity(file)
                let actual = try Self.hashBookFile(file, checkCancellation: check)
                guard try ReaderBookFolder.FileIdentity(file) == before,
                      stamp == nil || stamp?.metadata.identity == before else { return Availability.State.changed }
                return actual == (identity.fingerprint, identity.bytes) ? Availability.State.verified : .changed
            }
            #if READER_LIBRARY_TESTS
            candidateHashes += 1
            #endif
            if state == .verified, let stamp {
                // The coordinated read can suspend across a file replacement or account switch.
                guard partition == partitionRevision, try VerifiedFile(url, identity) == stamp else { return .changed }
                rememberVerification(url, stamp)
            }
            return state
        } catch is CancellationError { throw CancellationError() }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return .missing }
        catch {
            switch ReaderFailure.importFailure(from: error) {
            case ReaderFailure.importPermissionDenied: return .permission
            case ReaderFailure.importSourceUnavailable: return .offline
            default: return .missing
            }
        }
    }

    private func checkFile(_ expected: ExpectedFile, book: ReaderBook, partition: UUID,
                           locations: [ReaderBookFolder.Location], search: Bool,
                           searchIfMissing: Bool = false, materialize: Bool = false, cache: VerificationCache = .bypass) async throws -> Availability.File {
        var bindingKey = expected.reference?.key
        var state: Availability.State = .missing
        var url: URL?
        if let ref = expected.reference {
            if let folder = try? linkedBookFolder(ref.location) {
                if let path = try? folder.file(ref.path) {
                    url = path
                    state = try await verifyCandidate(path, expected: expected, access: folder.access,
                                                      materialize: materialize, cache: cache)
                } else { state = .changed }
            } else { state = .permission }
        } else if FileManager.default.fileExists(atPath: expected.managed.path) {
            url = expected.managed
            state = try await verifyCandidate(expected.managed, expected: expected, access: nil, cache: cache)
        } else if expected.cloud { state = .download }
        try checkTarget(book, partition: partition)
        let needsRevisionBinding = expected.folderBacked && expected.reference == nil
        let automatic = searchIfMissing && !search && state == .missing
        let scanFolders = search || automatic
        if (scanFolders || needsRevisionBinding) && state != .verified {
            typealias Candidate = (location: ReaderBookFolder.Location, path: String, url: URL)
            var matches = [String: Candidate]()
            var placeholders = [String: Candidate]()
            for location in locations {
                try Task.checkCancellation()
                guard let folder = try? linkedBookFolder(location.id), folder.bookmark == location.bookmark else {
                    if state == .missing { state = .permission }
                    continue
                }
                let siblingInbox = folder.siblingInbox
                let includeHistory = expected.revision != nil
                let format = expected.format
                let bytes = expected.identity.bytes
                let candidates: [(path: String, url: URL)]
                let listingFailed: Bool
                do {
                    (candidates, listingFailed) = try await folder.access.coordinatedRead { root, check in
                        var entries = [ReaderBookFolder.Entry]()
                        var offline = false
                        if scanFolders {
                            do {
                                entries = try ReaderBookFolder.list(in: root, siblingInbox: siblingInbox,
                                                                     checkCancellation: check).entries
                            } catch is CancellationError { throw CancellationError() }
                            catch {
                                if !needsRevisionBinding { return ([], true) }
                                offline = true
                            }
                        }
                        if includeHistory,
                           let history = try? ReaderBookFolder.file(ReaderBookFolder.revisionFolder, in: root),
                           let revisions = try? ReaderBookFolder.list(in: history, revisions: true, checkCancellation: check) {
                            entries += revisions.entries.map {
                                .init(relativePath: ReaderBookFolder.revisionFolder + "/" + $0.relativePath, format: $0.format)
                            }
                        }
                        let candidates = try entries.compactMap { entry -> (String, URL)? in
                            try check()
                            guard entry.format == format,
                                  let candidate = try? ReaderBookFolder.file(entry.relativePath, in: root, siblingInbox: siblingInbox),
                                  let size = try? candidate.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                                  Int64(size) == bytes else { return nil }
                            return (entry.relativePath, candidate)
                        }
                        return (candidates, offline)
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if state == .missing { state = .offline }
                    continue
                }
                try checkTarget(book, partition: partition)
                if listingFailed && state == .missing { state = .offline }
                for (path, candidate) in candidates {
                    try Task.checkCancellation()
                    guard matches[candidate.path] == nil else { continue }
                    let checked = try await verifyCandidate(candidate, expected: expected, access: folder.access,
                                                            cache: automatic ? .reuse : .bypass)
                    try checkTarget(book, partition: partition)
                    if checked == .verified { matches[candidate.path] = (location, path, candidate) }
                    if (materialize || needsRevisionBinding) && checked == .download {
                        placeholders[candidate.path] = (location, path, candidate)
                    }
                }
            }
            if matches.isEmpty, placeholders.count == 1, let pending = placeholders.values.first {
                if materialize,
                   let folder = try linkedBookFolder(pending.location.id), folder.bookmark == pending.location.bookmark {
                    state = try await verifyCandidate(pending.url, expected: expected, access: folder.access, materialize: true)
                    try checkTarget(book, partition: partition)
                    if state == .verified { matches[pending.url.path] = pending }
                } else if needsRevisionBinding {
                    state = .download
                    url = pending.url
                }
            }
            if matches.count == 1, let (location, path, candidate) = matches.values.first {
                try Task.checkCancellation()
                // A provider may have restored the old file while we were scanning.
                if automatic, let url, FileManager.default.fileExists(atPath: url.path) {
                    return try await checkFile(expected, book: book, partition: partition, locations: locations,
                                               search: false, cache: cache)
                }
                try bindFile(expected, book: book, partition: partition, location: location, path: path,
                             reuseVerified: automatic)
                bindingKey = ReaderBookFolder.Reference(location.id, path).key
                state = .verified
                url = candidate
            } else if matches.count > 1 { state = .ambiguous }
        }
        guard let current = try expectedFile(book, revision: expected.revision != nil),
              current.identity == expected.identity, current.reference?.key == bindingKey else {
            throw ReaderBookFolder.Failure.fileChanged
        }
        return .init(state: state, url: url, cloudAsset: expected.cloud, bindingKey: bindingKey)
    }

    private func synchronizedFolderFile(_ expected: ExpectedFile, book: ReaderBook) async throws -> URL? {
        let locations = try bookFolderLocations()
        let file = try await checkFile(expected, book: book, partition: partitionRevision, locations: locations,
                                       search: expected.reference == nil, materialize: true, cache: .reuse)
        return file.state == .verified ? file.url : nil
    }

    func synchronizedFolderRevision(_ id: String, for scope: ReaderBookGeneration) async throws -> URL? {
        let book = try offlineBook(scope, partition: partitionRevision)
        guard let expected = try expectedFile(book, revision: true), expected.revision == id else { return nil }
        return try await synchronizedFolderFile(expected, book: book)
    }

    private func bindFile(_ expected: ExpectedFile, book: ReaderBook, partition: UUID,
                          location: ReaderBookFolder.Location, path: String, reuseVerified: Bool = false) throws {
        guard let folder = try linkedBookFolder(location.id), folder.bookmark == location.bookmark,
              folder.access.url == location.url else { throw ReaderBookFolder.Failure.unavailable }
        let url = try folder.file(path)
        if reuseVerified { try verifyForReading(url, expected.identity) }
        else { try Self.verifyBookFile(url, expected.identity) }
        let database = try store()
        try database.transaction {
            try checkTarget(book, partition: partition)
            let ref = ReaderBookFolder.Reference(location.id, path)
            guard let current = try expectedFile(book, revision: expected.revision != nil),
                  current.identity == expected.identity,
                  current.reference?.key == expected.reference?.key || current.reference?.key == ref.key,
                  try database.migration(book.generation)?.completed != false,
                  try database.bookFolderBookmark(location.id) == folder.bookmark else { throw ReaderBookFolder.Failure.unavailable }
            if current.reference?.key == ref.key { return }
            if let id = expected.revision {
                try database.locateRevision(id, scope: book.generation, reference: ref)
            } else {
                try database.saveBookFolderPath(ref.key, for: book.generation)
            }
        }
    }

    func fileAvailability(_ scope: ReaderBookGeneration, search: Bool = false,
                          reuseVerified: Bool = false, searchMissingOriginal: Bool = false) async throws -> ReaderBookFolder.Availability {
        let cache: VerificationCache = reuseVerified && !search ? .reuse : .refresh
        let partition = partitionRevision
        let book = try offlineBook(scope, partition: partition)
        var locations = try bookFolderLocations()
        if !locations.contains(where: { $0.id.isEmpty }), let bookmark = try store().bookFolderBookmark() {
            locations.append(.init(id: "", name: "只读书架", bookmark: bookmark, url: try? ReaderMarkdownWorkspace.resolve(bookmark), writable: false))
        }
        guard let original = try expectedFile(book, revision: false) else { throw ReaderFailure.missingBook }
        let source = try await checkFile(original, book: book, partition: partition, locations: locations,
                                         search: search, searchIfMissing: searchMissingOriginal, cache: cache)
        let sourceIdentity = try source.state == .verified ? source.url.map(ReaderBookFolder.FileIdentity.init) : nil
        var revision: Availability.File?
        if let target = try expectedFile(book, revision: true) {
            revision = try await checkFile(target, book: book, partition: partition, locations: locations, search: search, cache: cache)
        } else if book.pdfRevisionID != nil || book.epubRevisionID != nil {
            revision = .init(state: .pending, url: nil, cloudAsset: false)
        }
        try checkTarget(book, partition: partition)
        if let sourceIdentity, let url = source.url {
            guard try store().bookFolderPath(for: scope) == source.bindingKey,
                  try ReaderBookFolder.FileIdentity(url) == sourceIdentity else { throw ReaderBookFolder.Failure.fileChanged }
        }
        return .init(partition: partition, book: book, original: source, revision: revision, locations: locations)
    }

    struct ChangedBookPreview: Sendable {
        let report: ReaderBookFolder.Availability
        let revision: Bool
        let candidate: ReaderBook
        let pages: Int?
        let identity: ReaderBookFolder.FileIdentity
        let filename: String
        var transfer: OriginalTransfer?
    }

    // Keep an immutable preview. If a second window edits reading data before
    // confirmation, require a new preview instead of losing the intervening edit.
    struct OriginalTransfer: Sendable {
        let original: ReaderBook
        let bookmarks: [ReaderBookmark]
        let marks: [ReaderTextMark]
        let pdf: [ReaderPDFMark]
        var locations: [ReaderLocation] = []
        var unresolved = 0
    }

    private func transferSource(_ old: ReaderBook) throws -> OriginalTransfer {
        let database = try store()
        guard let state = try readingState(for: old.id), state.book.generation == old.generation,
              state.book.pdfRevisionID == nil, state.book.epubRevisionID == nil,
              try database.pendingPDFEdits(for: old.id).isEmpty else { throw ReaderFailure.pdfRevisionChanged }
        return OriginalTransfer(original: state.book, bookmarks: state.bookmarks.sorted { $0.id < $1.id },
            marks: try textMarks(for: old.generation, database: database).sorted { $0.id < $1.id },
            pdf: old.format == .pdf ? try pdfMarks(for: old.generation, database: database) : [])
    }

    @concurrent
    private static func resolveTransfer(_ input: OriginalTransfer, file: URL, candidate: ReaderBook,
                                        pages: Int?) async throws -> OriginalTransfer {
        var result = input
        let old = input.original
        let publication = try candidate.format == .pdf ? nil : EPUBPackage.openReflow(file: file, format: candidate.format)
        let spine = publication?.spine ?? []
        let byID = Dictionary(grouping: spine.indices) { spine[$0].resource.id }
        let byPath = Dictionary(grouping: spine.indices) { spine[$0].resource.reference?.path }
        func resolve(_ saved: ReaderLocation) throws -> ReaderLocation? {
            guard let publication else {
                guard let page = saved.pageIndex, page >= 0, page < (pages ?? 0) else { return nil }
                return saved
            }
            guard saved.publicationRevision == nil || saved.publicationRevision == old.id else { return nil }
            var anchor = saved
            anchor.publicationRevision = candidate.id
            if anchor.epubRangeEnd != nil {
                guard let match = try EBookSpineSelection.resolve(anchor, in: publication, revision: candidate.id),
                      let last = match.fragments.last else { return nil }
                let end = EBookSpineSelection.Point(section: last.section, offset: last.range.upperBound)
                return try EBookSpineSelection.location(from: match.start, to: end, in: publication,
                                                        revision: candidate.id)?.location
            }
            let indices = saved.resource.flatMap { byPath[$0] } ?? saved.spineID.flatMap { byID[$0] } ?? []
            guard indices.count == 1, let index = indices.first else { return nil }
            let chapter = try publication.chapter(at: index)
            anchor.spineID = publication.spine[index].resource.id
            anchor.resource = chapter.reference.path
            if chapter.isFixedPage && anchor.selector == nil { return anchor }
            guard let range = EBookAnchor.resolve(anchor, in: chapter, revision: candidate.id),
                  var updated = EBookAnchor.location(in: chapter, range: range, revision: candidate.id,
                    spineID: publication.spine[index].resource.id, sectionCount: publication.spine.count,
                    reachedEnd: saved.reachedPublicationEnd == true) else { return nil }
            updated.chapterPath = saved.chapterPath
            updated.pagePoint = saved.pagePoint
            return updated
        }
        let all = [old.location, old.alternateLocation].compactMap { $0 } + input.bookmarks.map(\.location) + input.marks.map(\.location)
        for saved in all {
            try Task.checkCancellation()
            if let resolved = try resolve(saved) {
                result.locations.append(resolved)
            } else {
                // Keep the original quotation and edition for manual relocation.
                // Never relabel an unverified selector as belonging to the new file.
                result.locations.append(saved)
                result.unresolved += 1
            }
        }
        if let pages {
            result.unresolved += input.pdf.filter { $0.pageIndex >= pages || $0.nativeOriginID != nil }.count
        }
        return result
    }

    private func applyTransfer(_ plan: OriginalTransfer, preview: ChangedBookPreview, to book: inout ReaderBook,
                               database: ReaderDatabase) throws {
        var old = plan.original
        let live = try transferSource(old)
        guard !preview.revision, preview.candidate.id == book.id, old.format == book.format,
              live.original == old, live.bookmarks == plan.bookmarks, live.marks == plan.marks, live.pdf == plan.pdf
        else { throw ReaderBookFolder.Failure.fileChanged }
        var locations = plan.locations.makeIterator()
        book.status = old.status
        book.manualStatusRevision = old.manualStatusRevision
        book.lastReadAt = old.lastReadAt
        book.positionRevision = old.positionRevision
        book.alternateLastReadAt = old.alternateLastReadAt
        book.alternatePositionRevision = old.alternatePositionRevision
        if old.location != nil { book.location = locations.next() }
        if old.alternateLocation != nil { book.alternateLocation = locations.next() }
        if old.metadataEdited == true {
            book.title = old.title
            book.author = old.author
            book.language = old.language
            book.metadataEdited = true
        }
        for bookmark in live.bookmarks {
            guard let location = locations.next() else { throw ReaderFailure.invalidCloudData }
            let copy = ReaderBookmark(bookID: book.id, location: location, title: bookmark.title,
                createdAt: bookmark.createdAt, libraryGeneration: book.libraryGeneration, hasCustomTitle: bookmark.hasCustomTitle)
            try database.save(copy, kind: .bookmark, id: copy.id)
        }
        for mark in live.marks {
            guard let location = locations.next() else { throw ReaderFailure.invalidCloudData }
            let copy = ReaderTextMark(bookID: book.id, location: location, color: mark.color, note: mark.note,
                createdAt: mark.createdAt, libraryGeneration: book.libraryGeneration, style: mark.style)
            try database.save(copy, kind: .textMark, id: copy.id)
        }
        // Embedded annotations are imported from the new PDF by catalogBook.
        for mark in live.pdf where mark.nativeOriginID == nil && mark.pageIndex < (preview.pages ?? 0) {
            try savePromotedMark(mark, index: mark.pageIndex, native: nil, book: book, database: database)
        }
        try copyMemberships(from: old.generation, to: book, database: database)
        old.removedAt = Date()
        try database.save(old, kind: .book, id: old.id)
    }

    private func replacementSource(_ report: ReaderBookFolder.Availability, revision: Bool) throws
        -> (ReaderImportSource, ReaderBookFolder.Reference, FolderAccess, ReaderFileIdentity) {
        try checkTarget(report.book, partition: report.partition)
        guard let row = revision ? report.revision : report.original, row.state == .changed,
              let expected = try expectedFile(report.book, revision: revision, includeCloud: false),
              let ref = expected.reference, ref.key == row.bindingKey,
              let location = report.locations.first(where: { $0.id == ref.location }),
              let folder = try linkedBookFolder(ref.location), location.bookmark == folder.bookmark,
              location.url == folder.access.url, !revision || location.writable,
              try store().migration(report.book.generation)?.completed != false else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let url = try folder.file(ref.path)
        guard row.url == url else { throw ReaderBookFolder.Failure.fileChanged }
        return (ReaderImportSource(url, folderAccess: folder.access), ref, folder, expected.identity)
    }

    private func validateReplacement(_ preview: ChangedBookPreview) throws {
        let (source, _, _, _) = try replacementSource(preview.report, revision: preview.revision)
        guard try ReaderBookFolder.FileIdentity(source.url) == preview.identity else {
            throw ReaderBookFolder.Failure.fileChanged
        }
    }

    func previewChangedBook(_ report: ReaderBookFolder.Availability, revision: Bool) async throws -> ChangedBookPreview {
        let (source, _, _, expected) = try replacementSource(report, revision: revision)
        let stage = try root().appending(path: "Books/.\(UUID()).preview")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (identity, fingerprint, size) = try await source.coordinatedRead { file, check in
            let identity = try ReaderBookFolder.FileIdentity(file)
            let (fingerprint, size) = try Self.copyAndHash(source: file, destination: stage, checkCancellation: check)
            return (identity, fingerprint, size)
        }
        guard fingerprint != expected.fingerprint else { throw ReaderBookFolder.Failure.fileChanged }
        let filename = revision ? "Revision-\(fingerprint.prefix(12)).\(source.url.pathExtension)" : source.url.lastPathComponent
        let (candidate, document) = try await prepareCatalogBook(at: stage, filename: filename, fingerprint: fingerprint,
            size: size, partition: report.partition, external: true, requireNew: true)
        guard candidate.format.rawValue == source.url.pathExtension.lowercased() else { throw ReaderFailure.invalidFormat }
        var preview = ChangedBookPreview(report: report, revision: revision, candidate: candidate,
            pages: document?.isLocked == false ? document?.pageCount : nil, identity: identity, filename: filename)
        if !revision, candidate.format == report.book.format, !candidate.requiresPassword,
           report.book.epubRevisionID == nil, report.book.pdfRevisionID == nil {
            let source = try transferSource(report.book)
            preview.transfer = try await Self.resolveTransfer(source, file: stage, candidate: candidate, pages: preview.pages)
        }
        try validateReplacement(preview)
        return preview
    }

    func registerChangedBook(_ preview: ChangedBookPreview, replacingOriginal: Bool = false) async throws -> ReaderBook {
        guard !replacingOriginal || preview.transfer != nil else { throw ReaderBookFolder.Failure.unavailable }
        let (source, ref, folder, _) = try replacementSource(preview.report, revision: preview.revision)
        try validateReplacement(preview)
        let stage = try root().appending(path: "Books/.\(UUID()).register")
        defer { try? FileManager.default.removeItem(at: stage) }
        let actual = try await source.coordinatedRead { file, check in
            try Self.copyAndHash(source: file, destination: stage, checkCancellation: check)
        }
        guard actual == (preview.candidate.id, preview.candidate.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
        try validateReplacement(preview)
        // Only a confirmed original may take over its previous path. Keep revision
        // files in their history directory and publish a separate readable copy.
        let linked = LinkedOriginal(bookmark: folder.bookmark, relativePath: ref.path, location: ref.location)
        return try await catalogBook(at: stage, filename: preview.filename, fingerprint: actual.0, size: actual.1,
            partition: preview.report.partition, linked: preview.revision ? nil : linked,
            inbox: preview.revision ? folder : nil, replacement: preview,
            transfer: replacingOriginal ? preview.transfer : nil)
    }

    func locateOriginal(in directory: ReaderImportSource, for report: ReaderBookFolder.Availability) async throws {
        guard let name = report.originalFilename, !name.contains("/") else { throw ReaderBookFolder.Failure.fileUnavailable }
        let file = try ReaderBookFolder.file(name, in: directory.url)
        try ReaderBookFolder.validateFile(file)
        let source = ReaderImportSource(file, folderAccess: directory)
        try await locateFile(source, for: report, revision: false, category: nil)
    }

    // A nil category only permits rebinding in place, never publishing a copy.
    func locateFile(_ source: ReaderImportSource, for report: ReaderBookFolder.Availability,
                    revision: Bool, category: String?) async throws {
        let book = report.book
        try checkTarget(book, partition: report.partition)
        guard let expected = try expectedFile(book, revision: revision) else { throw ReaderFailure.cloudFileNotReady }
        guard let previous = revision ? report.revision : report.original,
              previous.bindingKey == expected.reference?.key else { throw ReaderBookFolder.Failure.fileChanged }
        let inside = try containingLocation(source.url, in: report.locations)
        guard let location = inside ?? report.locations.first(where: { $0.id == category && $0.writable }),
              let folder = try linkedBookFolder(location.id), folder.bookmark == location.bookmark,
              folder.access.url == location.url else { throw ReaderBookFolder.Failure.unavailable }
        let stage = try root().appending(path: "Books/.\(UUID()).locate")
        defer { try? FileManager.default.removeItem(at: stage) }
        let actual = try await source.coordinatedRead { file, check in
            try Self.copyAndHash(source: file, destination: stage, checkCancellation: check)
        }
        guard actual == (expected.identity.fingerprint, expected.identity.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
        try checkTarget(book, partition: report.partition)
        guard try store().bookFolderBookmark(location.id) == location.bookmark,
              try ReaderMarkdownWorkspace.resolve(location.bookmark) == location.url,
              try store().migration(book.generation)?.completed != false,
              try expectedFile(book, revision: revision)?.reference?.key == expected.reference?.key else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let path: String
        if let inside, let root = inside.url, let relative = try ReaderBookFolder.relativePath(of: source.url, in: root, siblingInbox: inside.siblingInbox) {
            path = relative
        } else {
            guard category != nil, try !location.id.isEmpty || store().inboxEnabled() else { throw ReaderBookFolder.Failure.unavailable }
            path = try publishInbox(stage, in: folder.access.url, useInbox: location.id.isEmpty && !revision,
                                          revisions: revision, siblingInbox: folder.siblingInbox, name: revision ? expected.identity.fingerprint + "." + expected.format.rawValue : source.url.lastPathComponent,
                                          format: expected.format, fingerprint: actual.0, size: actual.1, operation: UUID()) { _ in }
        }
        try bindFile(expected, book: book, partition: report.partition, location: location, path: path)
    }

    func downloadLinkedFile(_ report: ReaderBookFolder.Availability, revision: Bool) async throws {
        try checkTarget(report.book, partition: report.partition)
        guard let request = revision ? report.revision : report.original, request.state == .download,
              let expected = try expectedFile(report.book, revision: revision), let ref = expected.reference,
              ref.key == request.bindingKey else { throw ReaderBookFolder.Failure.unavailable }
        let (url, access) = try sourceURL(expected)
        guard url == request.url else { throw ReaderBookFolder.Failure.fileChanged }
        if (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
        let source = ReaderImportSource(url, folderAccess: access)
        let identity = expected.identity
        try await source.coordinatedRead { file, check in
            guard try Self.hashBookFile(file, checkCancellation: check) == (identity.fingerprint, identity.bytes)
            else { throw ReaderBookFolder.Failure.fileChanged }
        }
        try checkTarget(report.book, partition: report.partition)
        guard let current = try expectedFile(report.book, revision: revision), current.reference?.key == ref.key,
              try sourceURL(current).0 == url, current.identity == identity else { throw ReaderBookFolder.Failure.fileChanged }
    }

    struct OfflineEdition: Identifiable, Sendable {
        let id: String
        let date: Date
        let format: ReaderFormat
        let url: URL
        let identity: ReaderFileIdentity
    }

    func offlineEditions(_ report: ReaderBookFolder.Availability) throws -> [OfflineEdition] {
        try checkTarget(report.book, partition: report.partition)
        let scope = report.book.generation
        let selected = report.book.pdfRevisionID ?? report.book.epubRevisionID
        var choices = [OfflineEdition]()
        for row in try legacyRevisions()[scope] ?? [] where row.id != selected {
            try Task.checkCancellation()
            let date: Date
            switch row.request {
            case .original: continue
            case .pdf(let pdf):
                guard pdf.retired != true else { continue }
                date = pdf.createdAt
            case .epub(let epub): date = epub.createdAt
            }
            let candidate = ExpectedFile(revision: row.id, identity: row.identity, format: row.format,
                managed: try legacyURL(row), reference: try revisionReference(row.id, scope: scope), cloud: false)
            guard let (url, _) = try? sourceURL(candidate), !ReaderBookFolder.placeholder(url),
                  (try? Self.verifyBookFile(url, row.identity)) != nil else { continue }
            choices.append(.init(id: row.id, date: date, format: row.format, url: url, identity: row.identity))
        }
        return choices.sorted { $0.date > $1.date }
    }

    // Keep the record and binding intact so restoring the file from Trash repairs the revision.
    @discardableResult
    func trashPDFRevisionFile(_ copy: OfflineEdition, report: ReaderBookFolder.Availability) throws -> URL? {
        try checkTarget(report.book, partition: report.partition)
        let scope = report.book.generation
        let database = try store()
        guard let revision = try pdfRevision(copy.id, for: scope.bookID), revision.retired != true,
              revision.file == copy.identity, report.book.pdfRevisionID != copy.id,
              report.book.promotedPDFRevisionID != copy.id else { throw ReaderFailure.pdfRevisionChanged }
        let ref = try revisionReference(copy.id, scope: scope)
        let target = ExpectedFile(revision: copy.id, identity: copy.identity, format: .pdf,
                                  managed: try revisionFile(for: copy.identity), reference: ref, cloud: false)
        let (url, access) = try sourceURL(target)
        defer { withExtendedLifetime(access) {} }
        guard copy.url == url, !ReaderBookFolder.placeholder(url),
              revision.folderBacked != true || ref != nil else { throw ReaderBookFolder.Failure.fileUnavailable }
        if let ref {
            let locations = try bookFolderLocations()
            guard ref.path.hasPrefix(ReaderBookFolder.revisionFolder + "/"),
                  ref.location == ReaderBookFolder.home || locations.contains(where: {
                      $0.id == ref.location && $0.writable
                  }) else { throw ReaderBookFolder.Failure.unavailable }
        }
        guard try !database.readingFileRevisions().contains(where: {
            $0.kind == .pdfRevision && $0.id != copy.id && $0.fingerprint == copy.identity.fingerprint
        }), try database.read(.book, id: copy.identity.fingerprint, as: ReaderBook.self) == nil else {
            throw ReaderFailure.storage(String(appLocalized: "此文件由多个版本或原件共用，不能移到废纸篓。"))
        }
        guard try database.pendingPDFEdits(for: scope.bookID).isEmpty else { throw ReaderFailure.pdfEditPending }
        return try trashVerifiedBookFile(url, identity: copy.identity)
    }

    @discardableResult
    private func trashVerifiedBookFile(_ url: URL, identity: ReaderFileIdentity, expectedStamp: FileStamp? = nil) throws -> URL? {
        try Task.checkCancellation()
        let resolvedURL = url.resolvingSymlinksInPath().standardizedFileURL
        func move(_ file: URL) throws -> URL? {
            guard file.resolvingSymlinksInPath().standardizedFileURL == resolvedURL
            else { throw ReaderBookFolder.Failure.fileChanged }
            let stamp = try FileStamp(file)
            guard expectedStamp == nil || expectedStamp == stamp else { throw ReaderBookFolder.Failure.fileChanged }
            try Self.verifyBookFile(file, identity)
            guard try FileStamp(file) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
            try Task.checkCancellation()
            var trashed: NSURL?
            #if os(iOS)
            do { try FileManager.default.trashItem(at: file, resultingItemURL: &trashed) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                guard (try? FileStamp(file)) == stamp else { throw error }
                _ = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                appropriateFor: file, create: true)
                guard try FileStamp(file) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
                try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
            }
            #else
            try FileManager.default.trashItem(at: file, resultingItemURL: &trashed)
            #endif
            guard (try? FileStamp(file)) != stamp else { throw ReaderBookFolder.Failure.fileUnavailable }
            return trashed as URL?
        }

        let appDocuments: URL?
        #if os(iOS)
        appDocuments = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        #else
        appDocuments = nil
        #endif
        let destination: URL?
        if let appDocuments, resolvedURL.pathComponents.starts(with: appDocuments.resolvingSymlinksInPath().pathComponents) {
            // The native trash operation owns coordination for the app's local Files location.
            destination = try move(url)
        } else {
            var coordinationError: NSError?
            var result: Result<URL?, Error>?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &coordinationError) { file in
                result = Result { try move(file) }
            }
            if let coordinationError { throw coordinationError }
            guard let result else { throw ReaderBookFolder.Failure.fileUnavailable }
            destination = try result.get()
        }
        verifiedFiles[url] = nil
        try? database?.saveVerificationStamp(nil, for: url.path)
        return destination
    }

    func retirePDFRevision(_ id: String, in scope: ReaderBookGeneration,
                           revertingMissingCurrent report: ReaderBookFolder.Availability? = nil) throws {
        let database = try store()
        try database.transaction {
            var book = try offlineBook(scope, partition: partitionRevision)
            guard let revision = try pdfRevision(id, for: book.id) else { throw ReaderFailure.missingBook }
            if let report {
                try checkTarget(report.book, partition: report.partition)
                guard report.book.generation == scope, book.pdfRevisionID == id,
                      book.supersededByPDFOriginal == nil, report.original.state == .verified,
                      report.revision?.state == .missing, revision.retired != true else {
                    throw ReaderFailure.pdfRevisionChanged
                }
            } else if book.pdfRevisionID == id {
                throw ReaderFailure.storage(String(appLocalized: "不能删除当前版本。"))
            }
            guard revision.retired != true else { return }
            let revisions = try pdfRevisions(for: book.id)
            guard !revisions.contains(where: { $0.parentID == id }),
                  try !database.pendingPDFEdits(for: book.id).contains(where: { $0.scope == scope && $0.parentID == id })
            else { throw ReaderFailure.storage(String(appLocalized: "此版本还有子修订。")) }
            if let report {
                // Recheck both files after confirmation. A download or a changed binding invalidates the action.
                _ = try file(for: book)
                var info = stat()
                guard let target = try expectedFile(book, revision: true), !target.cloud,
                      target.reference?.key == report.revision?.bindingKey,
                      target.identity == revision.file, target.revision == id else { throw ReaderFailure.pdfRevisionChanged }
                let (url, access) = try sourceURL(target)
                defer { withExtendedLifetime(access) {} }
                guard (report.revision?.url ?? target.managed) == url,
                      lstat(url.path, &info) != 0, errno == ENOENT else { throw ReaderFailure.pdfRevisionChanged }
                book.pdfRevisionID = nil
                try database.save(book, kind: .book, id: book.id)
            }
            // Clear the selection inside this transaction before checking other references.
            // A real citation or page dependency rolls the selection back with the deletion.
            let citationIDs = [id] + (revision.restoredCitationSources ?? []).compactMap(\.revision)
            let otherPages = Set(revisions.lazy.filter { $0.id != id }.flatMap(\.pages))
            let uniquePages = Set(revision.pages.filter { ReaderPDFAnchor.originalIndex(of: $0) == nil }).subtracting(otherPages)
            guard try !citationIDs.contains(where: database.referencesPDFRevision),
                  try !hasPDFPageReferences(uniquePages, in: scope, database: database)
            else { throw ReaderFailure.storage(String(appLocalized: "此版本仍被引用。")) }
            var retired = revision
            retired.retired = true
            try database.save(retired, kind: .pdfRevision, id: id)
        }
    }

    private func hasPDFPageReferences(_ pages: Set<String>, in scope: ReaderBookGeneration,
                                      database: ReaderDatabase) throws -> Bool {
        guard !pages.isEmpty else { return false }
        if try pdfMarks(for: scope, database: database).contains(where: { $0.pageID.map(pages.contains) ?? false }) {
            return true
        }
        return try database.read(.bookmark, as: ReaderBookmark.self).contains {
            $0.bookID == scope.bookID && ($0.libraryGeneration ?? 0) == scope.number &&
                ($0.location.pdfPageID.map(pages.contains) ?? false)
        }
    }

    struct PDFOriginalReplacement: Sendable {
        let book: ReaderBook
        let archivedMarks: Int
        let archivedBookmarks: Int
    }

    func replacePDFOriginal(with id: String, in scope: ReaderBookGeneration) async throws -> PDFOriginalReplacement {
        guard directSource == nil else { throw ReaderFailure.invalidFormat }
        let partition = partitionRevision
        let old = try offlineBook(scope, partition: partition)
        guard old.supersededByPDFOriginal == nil,
              let revision = try pdfRevision(id, for: scope.bookID), revision.retired != true,
              revision.file.fingerprint != old.id else { throw ReaderFailure.pdfRevisionChanged }

        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let stage = directory.appending(path: ".\(UUID().uuidString).promotion")
        let archive = directory.appending(path: ".\(UUID().uuidString).archive")
        defer {
            try? FileManager.default.removeItem(at: stage)
            try? FileManager.default.removeItem(at: archive)
        }
        if try await !copyLinkedRevisionForBackup(revision, to: stage) {
            let source = try file(for: revision)
            try Self.checkPDFEditIdentity(Self.copyAndHash(source: source, destination: stage), matches: revision.file)
        }

        let oldDestination = Self.fileURL(old, in: directory)
        if FileManager.default.fileExists(atPath: oldDestination.path) {
            try Self.verifyBookFile(oldDestination, .init(old))
        } else if try await !copyLinkedOriginalForBackup(old, to: archive) {
            let source = try await originalForReading(old)
            try Self.checkPDFEditIdentity(Self.copyAndHash(source: source, destination: archive), matches: .init(old))
        }

        let prepared = try await prepareCatalogBook(at: stage, filename: old.pdfImportName ?? "Document.pdf",
            fingerprint: revision.file.fingerprint, size: revision.file.bytes, partition: partition,
            external: false, requireNew: true)
        guard let document = prepared.1 else { throw ReaderFailure.invalidFormat }
        guard !revision.pages.isEmpty, revision.pages.count <= ReaderPDFRevision.maximumPages,
              revision.pages.allSatisfy(ReaderPDFAnchor.valid), Set(revision.pages).count == revision.pages.count,
              document.pageCount == revision.pages.count, try document.inspection().allowsEditing else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let order = ReaderPDFPageOrder(revision.pages)
        let database = try store()
        var published = [URL]()
        do {
            return try database.transaction {
                try Task.checkCancellation()
                var original = try offlineBook(scope, partition: partition)
                guard original.supersededByPDFOriginal == nil,
                      try pdfRevision(id, for: old.id) == revision,
                      try database.read(.book, id: prepared.0.id, as: ReaderBook.self) == nil,
                      try database.latestClosedGeneration(for: prepared.0.id) == prepared.0.libraryGeneration.map({ $0 - 1 }),
                      try !database.pendingPDFEdits(for: old.id).contains(where: { $0.scope == scope })
                else { throw ReaderFailure.pdfRevisionChanged }

                var book = prepared.0
                book.title = original.title
                book.author = original.author
                book.language = original.language
                book.metadataEdited = original.metadataEdited
                book.status = original.status
                book.lastReadAt = original.lastReadAt
                book.location = Self.promotedLocation(original.location, order: order)
                book.previousPDFOriginal = scope
                book.promotedPDFRevisionID = id
                let marks = try migratePDFMarks(to: &book, from: scope, revision: revision, document: document,
                                                order: order, database: database)
                var archivedBookmarks = 0
                for bookmark in try database.read(.bookmark, as: ReaderBookmark.self)
                where bookmark.bookID == old.id && (bookmark.libraryGeneration ?? 0) == scope.number {
                    guard let location = Self.promotedLocation(bookmark.location, order: order) else {
                        archivedBookmarks += 1
                        continue
                    }
                    let copy = ReaderBookmark(bookID: book.id, location: location, title: bookmark.title,
                        createdAt: bookmark.createdAt, libraryGeneration: book.libraryGeneration,
                        hasCustomTitle: bookmark.hasCustomTitle)
                    try database.save(copy, kind: .bookmark, id: copy.id)
                }
                try copyMemberships(from: scope, to: book, database: database)
                original.supersededByPDFOriginal = book.id
                // A folder-only original now also has a managed copy for citation downloads.
                try database.save(book, kind: .book, id: book.id)
                try database.save(original, kind: .book, id: original.id)

                for (source, target, identity) in [(archive, oldDestination, ReaderFileIdentity(old)),
                                                  (stage, Self.fileURL(book, in: directory), revision.file)] {
                    if !FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.moveItem(at: source, to: target)
                        published.append(target)
                    }
                    try Self.verifyBookFile(target, identity)
                }
                return .init(book: book, archivedMarks: marks, archivedBookmarks: archivedBookmarks)
            }
        } catch {
            for file in published { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    private static func checkPDFEditIdentity(_ actual: (String, Int64), matches expected: ReaderFileIdentity) throws {
        guard actual == (expected.fingerprint, expected.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
    }

    private static func promotedLocation(_ source: ReaderLocation?, order: ReaderPDFPageOrder) -> ReaderLocation? {
        guard var location = source, let index = order.index(for: location) else { return nil }
        location.pageIndex = index
        location.pdfPageID = ReaderPDFAnchor.originalID(at: index)
        location.progression = Double(index + 1) / Double(order.ids.count)
        location.reachedPublicationEnd = nil
        return location
    }

    private func migratePDFMarks(to book: inout ReaderBook, from scope: ReaderBookGeneration,
                                 revision: ReaderPDFRevision, document: PDFCatalogSource, order: ReaderPDFPageOrder,
                                 database: ReaderDatabase) throws -> Int {
        let marks = try pdfMarks(for: scope, database: database)
        let live = Dictionary(uniqueKeysWithValues: marks.map { ($0.id, $0) })
        let embedded = Dictionary(grouping: revision.embeddedAnnotations ?? [], by: \.pageID)
        var adopted: [String: ReaderPDFMark] = [:]
        for (index, pageID) in order.ids.enumerated() {
            try Task.checkCancellation()
            let manifest = Dictionary(uniqueKeysWithValues: (embedded[pageID] ?? []).map { ($0.name, $0) })
            try document.forEachAnnotation(on: index + 1) { annotation, dictionary in
                guard let native = ReaderPDFAnnotations.importedMark(annotation, in: dictionary,
                                                                    index: index, scope: book.generation) else { return }
                let snapshot = annotation.name.flatMap { manifest[$0] }
                let originalID = ReaderPDFAnchor.originalIndex(of: pageID).map { originalIndex in
                    let origin = ReaderPDFMark.originalIdentity(pageID: ReaderPDFAnchor.originalID(at: originalIndex),
                                                                annotation: annotation.identity)
                    return ReaderPDFMark.nativeID(origin, for: scope)
                }
                let sourceID = snapshot?.id ?? originalID
                if let sourceID, let mark = live[sourceID], order.index(for: mark) == index {
                    if mark.nativeOriginID != nil {
                        adopted[sourceID] = native
                    } else {
                        // The copy must retain its Synomancer annotation style.
                        try database.remove(.pdfMark, id: native.id)
                    }
                } else if let sourceID, try database.hasRecordHistory(.pdfMark, id: sourceID) {
                    try database.remove(.pdfMark, id: native.id)
                } else if snapshot != nil {
                    throw ReaderFailure.storage(String(appLocalized: "请先同步此版本的批注，再替换原件。"))
                } else {
                    try database.save(native, kind: .pdfMark, id: native.id)
                }
            }
        }
        book.nativePDFAnnotationVersion = ReaderPDFAnnotations.originalVersion
        book.nativePDFDrawingAnnotationsAdopted = true
        book.nativePDFInkGeometryAdopted = true
        book.nativePDFShapeGeometryAdopted = true
        var archived = 0
        for mark in marks {
            guard let index = order.index(for: mark) else {
                archived += 1
                continue
            }
            let native = adopted[mark.id]
            try savePromotedMark(mark, index: index, native: native, book: book, database: database)
        }
        return archived
    }

    private func copyMemberships(from scope: ReaderBookGeneration, to book: ReaderBook, database: ReaderDatabase) throws {
        for entry in try database.read(.membership, as: ReaderCollectionEntry.self)
        where entry.bookID == scope.bookID && (entry.libraryGeneration ?? 0) == scope.number {
            guard try database.read(.collection, id: entry.collectionID, as: ReaderCollection.self) != nil else { continue }
            var copy = ReaderCollectionEntry(collectionID: entry.collectionID, bookID: book.id, order: entry.order,
                                             libraryGeneration: book.libraryGeneration)
            if let key = entry.orderKey, entry.hasValidOrderKey {
                var updated = Data(key.dropLast(entry.bookID.utf8.count + 1))
                updated.append(contentsOf: book.id.utf8)
                updated.append(128)
                copy.orderKey = updated
            }
            try database.save(copy, kind: .membership, id: copy.id)
        }
    }

    private func savePromotedMark(_ mark: ReaderPDFMark, index: Int, native: ReaderPDFMark?,
                                  book: ReaderBook, database: ReaderDatabase) throws {
        let id = native?.id ?? UUID().uuidString
        guard var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mark)) as? [String: Any] else {
            throw ReaderFailure.invalidCloudData
        }
        fields["id"] = id
        fields["bookID"] = book.id
        fields["libraryGeneration"] = book.libraryGeneration
        fields["pageIndex"] = index
        fields["pageID"] = ReaderPDFAnchor.originalID(at: index)
        fields["nativeOriginID"] = native?.nativeOriginID
        // Native stamp flags refer to appearances in the original PDF.
        if native == nil {
            fields.removeValue(forKey: "nativeStampName")
            fields.removeValue(forKey: "nativeStampSignature")
        }
        let payload = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        try ReaderCloudMerge.decode(.init(kind: .pdfMark, id: id, version: id, payload: payload))
        try database.savePayload(payload, kind: .pdfMark, id: id)
    }

    struct PDFVersionHistory: Sendable {
        let report: ReaderBookFolder.Availability
        let revisions: [ReaderPDFRevision]
        let offlineCopies: [String: OfflineEdition]
        let missingFiles: Set<String>
    }

    func pdfVersionHistory(for scope: ReaderBookGeneration) async throws -> PDFVersionHistory {
        let report = try await fileAvailability(scope, reuseVerified: true)
        return try pdfVersionHistory(using: report)
    }

    func pdfVersionHistory(using report: ReaderBookFolder.Availability) throws -> PDFVersionHistory {
        guard report.book.format == .pdf else { throw ReaderFailure.missingBook }
        try checkTarget(report.book, partition: report.partition)
        let scope = report.book.generation
        let revisions = try pdfRevisions(for: scope.bookID)
        var copies: [String: OfflineEdition] = [:]
        var missingFiles = Set<String>()
        for revision in revisions where revision.id != report.book.pdfRevisionID {
            try Task.checkCancellation()
            let candidate = ExpectedFile(revision: revision.id, identity: revision.file, format: .pdf,
                                         managed: try revisionFile(for: revision.file),
                                         reference: try revisionReference(revision.id, scope: scope), cloud: false)
            guard let (url, _) = try? sourceURL(candidate) else { continue }
            var info = stat()
            if lstat(url.path, &info) != 0 && errno == ENOENT {
                missingFiles.insert(revision.id)
                continue
            }
            guard !ReaderBookFolder.placeholder(url), (try? verifyForReading(url, revision.file)) != nil else { continue }
            copies[revision.id] = .init(id: revision.id, date: revision.createdAt, format: .pdf,
                                         url: url, identity: revision.file)
        }
        if let id = report.book.pdfRevisionID, let revision = revisions.first(where: { $0.id == id }),
           let current = report.revision, current.state == .verified, let url = current.url {
            copies[id] = .init(id: id, date: revision.createdAt, format: .pdf, url: url, identity: revision.file)
        }
        return .init(report: report, revisions: revisions, offlineCopies: copies, missingFiles: missingFiles)
    }

    func openOfflineEdition(_ item: OfflineEdition, report: ReaderBookFolder.Availability,
                            includingSelected: Bool = false) async throws -> ReaderDirectBook {
        try checkTarget(report.book, partition: report.partition)
        let scope = report.book.generation
        let ref = try revisionReference(item.id, scope: scope)
        let access = try ref.flatMap { try linkedBookFolder($0.location)?.access }
        func verify() throws {
            try checkTarget(report.book, partition: report.partition)
            guard try pdfRevision(item.id, for: scope.bookID)?.retired != true,
                  includingSelected || (item.id != report.book.pdfRevisionID && item.id != report.book.epubRevisionID),
                  let row = try legacyRevisions()[scope]?.first(where: { $0.id == item.id }),
                  row.identity == item.identity, !ReaderBookFolder.placeholder(item.url),
                  try revisionReference(item.id, scope: scope)?.key == ref?.key else { throw ReaderBookFolder.Failure.fileChanged }
            let current = ExpectedFile(revision: row.id, identity: row.identity, format: row.format,
                managed: try legacyURL(row), reference: ref, cloud: false)
            guard try sourceURL(current).0 == item.url else { throw ReaderBookFolder.Failure.fileChanged }
            try Self.verifyBookFile(item.url, item.identity)
        }
        try verify()
        let direct = try await Self.openDirect(ReaderImportSource(item.url, folderAccess: access),
                                               storage: root().appending(path: "Revision Previews"))
        try verify()
        guard direct.book.id == item.identity.fingerprint else { throw ReaderBookFolder.Failure.fileChanged }
        return direct
    }

    func openVerifiedOriginal(_ report: ReaderBookFolder.Availability) async throws -> ReaderDirectBook {
        try checkTarget(report.book, partition: report.partition)
        let url = try await originalForReading(report.book)
        let linked = try? linkedOriginal(for: report.book)?.source
        let source = if let linked, linked.url == url { linked } else { ReaderImportSource(url) }
        let direct = try await Self.openDirect(source, storage: root().appending(path: "Original Previews"))
        try checkTarget(report.book, partition: report.partition)
        guard direct.book.id == report.book.id else { throw ReaderBookFolder.Failure.fileChanged }
        return direct
    }

    private func usesMigratedOriginal(_ book: ReaderBook) throws -> Bool {
        let database = try store()
        return try database.migration(book.generation)?.completed == true &&
            database.bookFolderPath(for: book.generation) != nil
    }

    private func migratedRevision(_ id: String, file: ReaderFileIdentity, scope: ReaderBookGeneration) throws -> URL? {
        guard let ref = try revisionReference(id, scope: scope) else { return nil }
        guard let folder = try linkedBookFolder(ref.location) else { throw ReaderBookFolder.Failure.unavailable }
        let url = try folder.file(ref.path)
        try verifyForReading(url, file)
        return url
    }

    private static func verifyBookFile(_ url: URL, _ identity: ReaderFileIdentity) throws {
        try ReaderBookFolder.validateFile(url)
        guard identity.isValid, try hashBookFile(url) == (identity.fingerprint, identity.bytes) else {
            throw ReaderBookFolder.Failure.fileChanged
        }
    }

    private struct LegacyRevision {
        let id: String
        let identity: ReaderFileIdentity
        let format: ReaderFormat
        let request: OfflineFile
    }

    private func legacyRevisions() throws -> [ReaderBookGeneration: [LegacyRevision]] {
        let database = try store()
        var result = [ReaderBookGeneration: [LegacyRevision]]()
        for pdf in try database.read(.pdfRevision, as: ReaderPDFRevision.self) {
            let scope = ReaderBookGeneration(bookID: pdf.bookID, number: pdf.libraryGeneration ?? 0)
            result[scope, default: []].append(.init(id: pdf.id, identity: pdf.file, format: .pdf, request: .pdf(pdf)))
        }
        for epub in try database.read(.epubRevision, as: ReaderDerivedEPUB.self) {
            result[epub.generation, default: []].append(.init(id: epub.id, identity: epub.file, format: .epub, request: .epub(epub)))
        }
        return result
    }

    private func legacyURL(_ revision: LegacyRevision) throws -> URL {
        try revision.format == .pdf ? revisionFile(for: revision.identity) : derivedFile(revision.identity)
    }

    func legacyBooks() throws -> [ReaderBookFolder.LegacyBook] {
        let database = try store()
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let linked = try database.bookFolderGenerations()
        let history = try legacyRevisions()
        var result = [ReaderBookFolder.LegacyBook]()
        for book in try database.read(.book, as: ReaderBook.self) where book.removedAt == nil {
            try Task.checkCancellation()
            guard book.generation.isValid, !linked.contains(book.generation), try !database.isClosed(book.generation) else { continue }
            let original = Self.fileURL(book, in: directory)
            let local = FileManager.default.isReadableFile(atPath: original.path)
            guard local || book.originalFileUploaded != false else { continue }
            let revisions = history[book.generation] ?? []
            var files = [String: ReaderFileIdentity]()
            var cloudFiles: Set<String> = local ? [] : [book.id]
            var revisionPaths = [String: URL]()
            var issue: String?
            for revision in revisions {
                guard revision.identity.isValid, files[revision.id] == nil else { issue = "修订记录无效"; continue }
                files[revision.id] = revision.identity
                let file = try legacyURL(revision)
                revisionPaths[revision.id] = file
                if !FileManager.default.isReadableFile(atPath: file.path) { cloudFiles.insert(revision.id) }
            }
            if let selected = book.pdfRevisionID ?? book.epubRevisionID, files[selected] == nil {
                issue = "当前修订记录尚未同步"
            }
            result.append(.init(partition: partitionRevision, book: book, original: original, revisions: files,
                                cloudFiles: cloudFiles, revisionPaths: revisionPaths, issue: issue,
                                previous: try database.migration(book.generation)))
        }
        return result.sorted { $0.book.title.localizedStandardCompare($1.book.title) == .orderedAscending }
    }

    func migrateLegacyBook(_ item: ReaderBookFolder.LegacyBook, to location: ReaderBookFolder.Location,
                           download: @Sendable (OfflineFile) async throws -> Void) async throws {
        let database = try store()
        let book = item.book
        let scope = book.generation
        func check() throws {
            try Task.checkCancellation()
            guard partitionRevision == item.partition else { throw ReaderFailure.cloudAccountChanged }
            guard let current = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                  current.generation == scope, current.removedAt == nil, current.title == book.title,
                  current.pdfRevisionID == book.pdfRevisionID, current.epubRevisionID == book.epubRevisionID,
                  current.format == book.format, current.bytes == book.bytes else { throw ReaderFailure.pdfRevisionChanged }
            guard try !database.isClosed(scope),
                  try database.bookFolderPath(for: scope) == nil,
                  try database.bookFolderBookmark(location.id) == location.bookmark,
                  try ReaderMarkdownWorkspace.resolve(location.bookmark) == location.url,
                  try !location.id.isEmpty || database.inboxEnabled() else { throw ReaderBookFolder.Failure.unavailable }
        }
        guard item.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        if try usesMigratedOriginal(book) { return }
        try check()
        guard item.issue == nil, let folder = try linkedBookFolder(location.id) else { throw ReaderFailure.cloudFileNotReady }
        let revisions = try legacyRevisions()[scope] ?? []
        func matches(_ values: [LegacyRevision]) -> Bool {
            values.count == item.revisions.count && values.allSatisfy { item.revisions[$0.id] == $0.identity }
        }
        guard matches(revisions) else { throw ReaderFailure.pdfRevisionChanged }
        if !FileManager.default.isReadableFile(atPath: item.original.path) {
            try await download(.original(book))
            try check()
        }
        try Self.verifyBookFile(item.original, ReaderFileIdentity(book))
        for revision in revisions {
            let file = try legacyURL(revision)
            if !FileManager.default.isReadableFile(atPath: file.path) {
                try await download(revision.request)
                try check()
            }
            try Self.verifyBookFile(file, revision.identity)
        }
        try check()
        let name = book.title.components(separatedBy: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:")))
            .joined(separator: "-")
        let filename = name + "." + book.format.rawValue
        var state = try database.transaction {
            try check()
            guard matches(try legacyRevisions()[scope] ?? []) else { throw ReaderFailure.pdfRevisionChanged }
            if let pending = try database.migration(scope), !pending.completed {
                guard pending.category == location.id else { throw ReaderBookFolder.Failure.unavailable }
                return pending
            }
            let value = ReaderBookFolder.Migration(operation: UUID(), category: location.id, filename: filename)
            try database.saveMigration(value, for: scope)
            return value
        }
        let operation = state.operation
        var published = [(String, ReaderFileIdentity)]()
        for revision in revisions {
            let file = revision.identity
            let path = try publishInbox(legacyURL(revision), in: folder.access.url, useInbox: false, revisions: true,
                                              name: file.fingerprint + "." + revision.format.rawValue, format: revision.format,
                                              fingerprint: file.fingerprint, size: file.bytes, operation: operation) { _ in }
            state.revisions[revision.id] = path
            published.append((path, file))
        }
        let path = try publishInbox(item.original, in: folder.access.url, useInbox: location.id.isEmpty, siblingInbox: folder.siblingInbox,
                                         name: state.filename, format: book.format, fingerprint: book.id,
                                         size: book.bytes, operation: operation) { _ in }
        published.append((path, ReaderFileIdentity(book)))
        for (relative, identity) in published {
            try Self.verifyBookFile(folder.file(relative), identity)
        }
        try database.transaction {
            try check()
            guard try database.migration(scope)?.operation == operation,
                  matches(try legacyRevisions()[scope] ?? []) else { throw ReaderFailure.pdfRevisionChanged }
            try database.saveBookFolderPath(ReaderBookFolder.Reference(location.id, path).key, for: scope)
            state.completed = true
            try database.saveMigration(state, for: scope)
        }
    }

    private func receiveInboxBook(_ entry: ReaderBookFolder.Entry, expected: String? = nil,
                                  to home: ReaderBookFolder.Location) async throws -> ReaderBook {
        let partition = partitionRevision
        guard entry.inInbox, try homeBookImportLocation() == home,
              let folder = try linkedBookFolder(entry.location), folder.bookmark == entry.bookmark else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let file = try folder.file(entry.relativePath)
        let identity = try ReaderBookFolder.FileIdentity(file)
        let book: ReaderBook
        if let owner = try linkedOwner(for: entry) {
            book = owner
        } else {
            guard let registered = try await openBookFolderEntry(entry, expected: expected, automaticHomeRegistration: false,
                                                                 uniqueRegistration: true) else { throw ReaderFailure.missingBook }
            book = registered
        }
        try Task.checkCancellation()
        guard partition == partitionRevision, expected == nil || book.id == expected else {
            throw ReaderBookFolder.Failure.fileChanged
        }
        var registered = entry
        registered.registered = true
        registered.fingerprint = book.id
        registered.identity = identity
        try await moveInboxBook(registered, to: home)
        return book
    }

    func moveInboxBook(_ entry: ReaderBookFolder.Entry, to category: ReaderBookFolder.Location) async throws {
        let partition = partitionRevision
        let database = try store()
        let sourceKey = ReaderBookFolder.Reference(entry.location, entry.relativePath).key
        guard entry.registered, let fingerprint = entry.fingerprint, try database.inboxEnabled(),
              entry.location != category.id || (ReaderBookFolder.isInboxLocation(entry.location) && !entry.inInbox),
              category.writable,
              try canMoveBook(to: category),
              let folder = try linkedBookFolder(entry.location), folder.bookmark == entry.bookmark,
              let target = try linkedBookFolder(category.id), target.bookmark == category.bookmark,
              target.access.url == category.url,
              try !database.pendingMoves().contains(where: { $0.scope.bookID == fingerprint }),
              let book = try database.read(.book, id: fingerprint, as: ReaderBook.self), book.removedAt == nil,
              try database.bookFolderPath(for: book.generation) == sourceKey else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let source = try folder.file(entry.relativePath)
        let contents = try pdfWriteback(book)?.output ?? ReaderFileIdentity(book)
        let operation = UUID()
        let stage = try root().appending(path: "Books/.\(operation).move")
        defer { try? FileManager.default.removeItem(at: stage) }
        let input = ReaderImportSource(source, folderAccess: folder.access)
        let identity = try await input.coordinatedRead { url, check in
            let identity = try ReaderBookFolder.FileIdentity(url)
            guard identity == entry.identity,
                  try Self.copyAndHash(source: url, destination: stage, checkCancellation: check) == (contents.fingerprint, contents.bytes)
            else { throw ReaderBookFolder.Failure.fileChanged }
            return identity
        }
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard try !database.pendingMoves().contains(where: { $0.scope.bookID == fingerprint }),
              try database.inboxEnabled(), try database.bookFolderBookmark(entry.location) == folder.bookmark,
              try database.bookFolderBookmark(category.id) == category.bookmark,
              try ReaderMarkdownWorkspace.resolve(category.bookmark) == target.access.url,
              try database.bookFolderPath(for: book.generation) == sourceKey,
              try ReaderBookFolder.FileIdentity(source) == identity else { throw ReaderBookFolder.Failure.unavailable }
        func intent(_ leaf: String) -> ReaderBookFolder.Move {
            .init(operation: operation, scope: book.generation, source: sourceKey, identity: identity,
                  category: category.id, target: leaf,
                  sourceGrant: Data(SHA256.hash(data: folder.bookmark)), targetGrant: Data(SHA256.hash(data: target.bookmark)))
        }
        let leaf = try publishBook(stage, to: target, name: entry.filename, format: book.format,
                                   fingerprint: contents.fingerprint, size: contents.bytes, operation: operation) { leaf in
            try database.transaction {
                if let pending = try database.pendingMoves().first(where: { $0.scope.bookID == fingerprint }),
                   pending.operation != operation { throw ReaderBookFolder.Failure.unavailable }
                guard try database.bookFolderPath(for: book.generation) == sourceKey,
                      try database.bookFolderBookmark(entry.location) == folder.bookmark,
                      try database.bookFolderBookmark(category.id) == target.bookmark else {
                    throw ReaderBookFolder.Failure.unavailable
                }
                try database.planMove(intent(leaf))
            }
        }
        try completeMove(intent(leaf), database: database)
    }

    private func canMoveBook(to category: ReaderBookFolder.Location) throws -> Bool {
        switch category.id {
        case ReaderBookFolder.home: try homeBookImportLocation() == category
        case ReaderBookFolder.localInbox: try localBookInboxLocation() == category
        default: try importLocations().contains(category)
        }
    }

    private func completeMove(_ move: ReaderBookFolder.Move, database: ReaderDatabase) throws {
        try Task.checkCancellation()
        let ref = try ReaderBookFolder.Reference(key: move.source)
        let legacy = move.sourceGrant == nil && move.targetGrant == nil && move.source.hasPrefix("Inbox/") && !move.category.isEmpty
        guard let folder = try linkedBookFolder(ref.location), let category = try linkedBookFolder(move.category),
              legacy || (move.sourceGrant == Data(SHA256.hash(data: folder.bookmark)) &&
                         move.targetGrant == Data(SHA256.hash(data: category.bookmark))),
              !ReaderBookFolder.isInboxLocation(move.category) || move.target.hasPrefix("Inbox/"),
              move.category != ReaderBookFolder.home || move.target.hasPrefix(ReaderBookFolder.homeBooks + "/"),
              let book = try database.read(.book, id: move.scope.bookID, as: ReaderBook.self),
              book.generation == move.scope, book.removedAt == nil else { throw ReaderBookFolder.Failure.unavailable }
        let source = try folder.file(ref.path)
        let target = try category.file(move.target)
        let contents = try pdfWriteback(book)?.output ?? ReaderFileIdentity(book)
        let key = ReaderBookFolder.Reference(move.category, move.target).key
        func currentPath() throws -> String {
            guard try database.inboxEnabled(), try database.bookFolderBookmark(ref.location) == folder.bookmark,
                  try database.bookFolderBookmark(move.category) == category.bookmark,
                  try database.pendingMoves().contains(move), try !database.isClosed(move.scope),
                  let path = try database.bookFolderPath(for: move.scope), path == move.source || path == key else {
                throw ReaderBookFolder.Failure.unavailable
            }
            return path
        }

        // A crash can occur after unlink and before the journal deletion commits.
        var info = stat()
        if lstat(source.path, &info) != 0 && errno == ENOENT {
            try ReaderBookFolder.validateFile(target)
            guard try Self.hashBookFile(target) == (contents.fingerprint, contents.bytes) else { throw ReaderBookFolder.Failure.fileChanged }
            try database.transaction {
                guard try currentPath() == key else { throw ReaderBookFolder.Failure.fileUnavailable }
                try database.finishMove(move)
            }
            return
        }
        try ReaderBookFolder.coordinateRemoval(of: source, keeping: target) {
            let targetIdentity = try ReaderBookFolder.FileIdentity(target)
            guard targetIdentity.device != move.identity.device || targetIdentity.inode != move.identity.inode,
                  try ReaderBookFolder.FileIdentity(source) == move.identity,
                  try Self.hashBookFile(target) == (contents.fingerprint, contents.bytes),
                  try Self.hashBookFile(source) == (contents.fingerprint, contents.bytes) else {
                throw ReaderBookFolder.Failure.fileChanged
            }
            try Task.checkCancellation()
            try database.transaction {
                guard try ReaderBookFolder.FileIdentity(target) == targetIdentity,
                      try ReaderBookFolder.FileIdentity(source) == move.identity else {
                    throw ReaderBookFolder.Failure.fileChanged
                }
                if try currentPath() == move.source {
                    try database.saveBookFolderPath(key, for: move.scope)
                }
            }
            // The new association is durable. Recheck both names while holding
            // the coordinator and the SQLite write lock before removing the old one.
            try database.transaction {
                guard try currentPath() == key,
                      try ReaderBookFolder.FileIdentity(target) == targetIdentity,
                      try ReaderBookFolder.FileIdentity(source) == move.identity else {
                    throw ReaderBookFolder.Failure.fileChanged
                }
                try database.finishMove(move)
                guard unlink(source.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        }
    }

    func stopMoveRecovery(_ operation: UUID) throws {
        let database = try store()
        try database.transaction {
            if let move = try database.pendingMoves().first(where: { $0.operation == operation }) {
                try database.finishMove(move)
            }
        }
    }

    struct BookRegistration: Sendable {
        let identity: ReaderFileIdentity
        let title: String
        let duplicate: ReaderBook?
        let matches: [ReaderBook]
        fileprivate let partition: UUID
        fileprivate let format: ReaderFormat?

        func supportsRevision(of book: ReaderBook) -> Bool {
            (format == .pdf && book.format == .pdf) || (format == .epub && book.format == .azw3)
        }
    }

    private func existingBook(forRegistration identity: ReaderFileIdentity) throws -> ReaderBook? {
        let database = try store()
        if let book = try database.read(.book, id: identity.fingerprint, as: ReaderBook.self), book.bytes == identity.bytes {
            return book
        }
        for revision in try database.readingFileRevisions(fingerprint: identity.fingerprint) {
            if let book = try database.read(.book, id: revision.scope.bookID, as: ReaderBook.self),
               book.generation == revision.scope { return book }
        }
        return nil
    }

    private func registrationSource(_ entry: ReaderBookFolder.Entry, home: URL?) async throws -> ReaderImportSource {
        if let home {
            guard let workspace = try await localBookWorkspace(),
                  workspace.url.resolvingSymlinksInPath() == home.resolvingSymlinksInPath() else {
                throw ReaderBookFolder.Failure.unavailable
            }
            return ReaderImportSource(try ReaderBookFolder.file(entry.relativePath, in: workspace.url), folderAccess: workspace)
        }
        guard let folder = try linkedBookFolder(entry.location), entry.bookmark == nil || entry.bookmark == folder.bookmark else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let url = try folder.file(entry.relativePath)
        if ReaderBookFolder.placeholder(url) { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
        return ReaderImportSource(url, folderAccess: folder.access)
    }

    func previewBookRegistration(_ entry: ReaderBookFolder.Entry, home: URL?) async throws -> BookRegistration {
        let partition = partitionRevision
        let source = try await registrationSource(entry, home: home)
        let (file, identity, stamp) = try await source.coordinatedRead { url, check in
            try ReaderBookFolder.validateFile(url)
            let stamp = try FileStamp(url)
            let (hash, size) = try Self.hashBookFile(url, checkCancellation: check)
            guard try FileStamp(url) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
            return (url, ReaderFileIdentity(fingerprint: hash, bytes: size), stamp)
        }
        defer { withExtendedLifetime(source) {} }
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        if let duplicate = try existingBook(forRegistration: identity) {
            return .init(identity: identity, title: duplicate.title, duplicate: duplicate, matches: [], partition: partition, format: nil)
        }
        let (book, _) = try await prepareCatalogBook(at: file, filename: entry.filename, fingerprint: identity.fingerprint,
                                                    size: identity.bytes, partition: partition, external: true, requireNew: false)
        guard try FileStamp(file) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
        let duplicate = try existingBook(forRegistration: identity)
        let key = Self.registrationTitle(book.title)
        let matches = try store().read(.book, as: ReaderBook.self).filter {
            $0.removedAt == nil && (Self.registrationTitle($0.title) == key || $0.originalTitle.map(Self.registrationTitle) == key)
        }.sorted { ($0.author, $0.format.rawValue, $0.id) < ($1.author, $1.format.rawValue, $1.id) }
        return .init(identity: identity, title: book.title, duplicate: duplicate, matches: matches,
                     partition: partition, format: book.format)
    }

    private static func registrationTitle(_ title: String) -> String {
        title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    private struct ExistingRegistration: Error {
        let book: ReaderBook
    }

    enum BookRegistrationResult: Sendable {
        case registered(ReaderBook)
        case duplicate(ReaderBook)
    }

    func registerFolderBook(_ entry: ReaderBookFolder.Entry, home: URL?, locally: Bool,
                            preview: BookRegistration, revisionOf target: ReaderBook? = nil) async throws -> BookRegistrationResult {
        guard preview.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        if let existing = try existingBook(forRegistration: preview.identity) { return .duplicate(existing) }
        if let target {
            guard preview.matches.contains(where: { $0.generation == target.generation }), preview.supportsRevision(of: target) else {
                throw ReaderFailure.invalidEdition
            }
            let access = try await registrationSource(entry, home: home)
            let stage = try root().appending(path: ".\(UUID().uuidString).\(entry.format.rawValue)")
            defer { try? FileManager.default.removeItem(at: stage) }
            let (hash, size) = try await access.coordinatedRead { url, check in
                try Self.copyAndHash(source: url, destination: stage, checkCancellation: check)
            }
            try Task.checkCancellation()
            guard preview.partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            guard ReaderFileIdentity(fingerprint: hash, bytes: size) == preview.identity else {
                throw ReaderBookFolder.Failure.fileChanged
            }
            if let existing = try existingBook(forRegistration: preview.identity) { return .duplicate(existing) }
            if target.format == .pdf {
                guard let document = PDFCatalogSource(url: stage), (1...ReaderPDFRevision.maximumPages).contains(document.pageCount) else {
                    throw ReaderFailure.invalidFormat
                }
                // External revisions have no proven page mapping. Keep the original anchors in their own edition.
                let pages = (0..<document.pageCount).map { _ in UUID().uuidString }
                _ = try savePDFRevision(from: stage, bookID: target.id, expectedParent: target.pdfRevisionID,
                                        pages: pages, expectedGeneration: target.generation.number, expectedFile: preview.identity)
            } else {
                do {
                    _ = try await importDerivedEPUB(from: stage, converter: entry.filename, for: target, expectedFile: preview.identity)
                } catch let duplicate as ExistingRegistration {
                    return .duplicate(duplicate.book)
                }
            }
            return .registered(try offlineBook(target.generation, partition: preview.partition))
        }
        do {
            let book: ReaderBook?
            if let home {
                book = try await registerHomeBook(path: entry.relativePath, root: home, digest: preview.identity.fingerprint,
                                                  automatic: false, uniqueRegistration: true)
            } else if entry.inInbox {
                guard let destination = try homeBookImportLocation() else { throw ReaderBookFolder.Failure.unavailable }
                book = try await receiveInboxBook(entry, expected: preview.identity.fingerprint, to: destination)
            } else {
                book = try await openBookFolderEntry(entry, expected: preview.identity.fingerprint, automaticHomeRegistration: false,
                                                     registerLocally: locally, uniqueRegistration: true)
            }
            guard let book else { throw ReaderFailure.missingBook }
            return .registered(book)
        } catch let duplicate as ExistingRegistration {
            return .duplicate(duplicate.book)
        }
    }

    func openHomeBook(_ entry: ReaderBookFolder.Entry, root: URL) async throws -> ReaderBook? {
        guard let access = try await localBookWorkspace(),
              access.url.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let source = ReaderImportSource(try ReaderBookFolder.file(entry.relativePath, in: root), folderAccess: access)
        let digest = try await source.coordinatedRead { url, check in try Self.hashBookFile(url, checkCancellation: check).0 }
        return try await registerHomeBook(path: entry.relativePath, root: root, digest: digest, automatic: false)
    }

    func allowsAutomaticHomeBook(_ fingerprint: String, requiresRegistration: Bool = false) throws -> Bool {
        let database = try store()
        guard try !database.isLocalBook(fingerprint) else { return false }
        if let book = try database.read(.book, id: fingerprint, as: ReaderBook.self) {
            return book.removedAt == nil
        }
        guard !requiresRegistration else { return false }
        return try database.latestClosedGeneration(for: fingerprint) == nil &&
            !database.containsReadingRevision(fingerprint: fingerprint)
    }

    func isLocalBook(_ fingerprint: String) throws -> Bool {
        try store().isLocalBook(fingerprint)
    }

    func publishHomePeerOriginal(_ source: URL, to destination: URL, fingerprint: String) throws -> Bool {
        // The catalog can change during the transfer. Check and publish in the same library turn.
        guard try allowsAutomaticHomeBook(fingerprint) else { return false }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Exclusive publication prevents a concurrent local write from being replaced.
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }

    func registerHomeBook(path: String, root: URL, digest: String, automatic: Bool,
                          uniqueRegistration: Bool = false) async throws -> ReaderBook? {
        let db = try store()
        let location = ReaderBookFolder.home
        guard let folder = try linkedBookFolder(location),
              folder.access.url.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path,
              let format = ReaderFormat(rawValue: (path as NSString).pathExtension.lowercased()) else {
            throw ReaderBookFolder.Failure.unavailable
        }
        if automatic, try db.isLocalBook(digest) { return nil }
        if automatic && !path.hasPrefix(ReaderBookFolder.homeBooks + "/") { return nil }
        if let book = try db.read(.book, id: digest, as: ReaderBook.self) {
            if automatic && book.removedAt != nil { return nil }
            if book.removedAt == nil {
                if let linked = try? linkedOriginal(for: book),
                   FileManager.default.fileExists(atPath: linked.source.url.path),
                   (linked.location == location && linked.relativePath == path ||
                    (try? Self.hashBookFile(linked.source.url).0) == digest) { return book }
                if try db.bookFolderPath(for: book.generation) == nil,
                   FileManager.default.fileExists(atPath: Self.fileURL(book, in: try self.root().appending(path: "Books")).path) {
                    return book
                }
            }
        } else if automatic {
            if try db.latestClosedGeneration(for: digest) != nil || db.containsReadingRevision(fingerprint: digest) {
                return nil
            }
        }
        let entry = ReaderBookFolder.Entry(relativePath: path, format: format, bookmark: folder.bookmark, location: location)
        return try await openBookFolderEntry(entry, expected: digest, automaticHomeRegistration: automatic, uniqueRegistration: uniqueRegistration)
    }

    func localBookWorkspace() async throws -> ReaderImportSource? {
        let directory: URL?
        if let fixed = try await Self.fixedIPadWorkDirectory() { directory = fixed }
        else { directory = try storedWorkDirectory() }
        if let directory {
            let access = ReaderImportSource(directory)
            _ = try Self.workSubdirectory(ReaderBookFolder.homeBooks, in: access.url)
            return access
        }
        #if os(iOS)
        if customRoot == nil {
            let directory = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
            _ = try Self.workSubdirectory(ReaderBookFolder.homeBooks, in: directory)
            return ReaderImportSource(directory)
        }
        #endif
        return nil
    }

    private func isHomeBook(_ reference: ReaderBookFolder.Reference) throws -> Bool {
        if reference.location == ReaderBookFolder.home { return true }
        // Older catalogs may link the local Books folder as their primary storage.
        guard reference.location.isEmpty, !reference.path.hasPrefix("Inbox/"),
              try store().iCloudBookDirectoryBookmark() == nil,
              try store().inboxEnabled(),
              let workspace = try? storedWorkDirectory(),
              let folder = try? linkedBookFolder("") else { return false }
        let books = try ReaderBookFolder.file(ReaderBookFolder.homeBooks, in: workspace)
        return folder.access.url.resolvingSymlinksInPath().path == books.resolvingSymlinksInPath().path
    }

    func localBookWorkspaceListing() async throws -> ReaderBookFolder.Listing? {
        let partition = partitionRevision
        guard let workspace = try await localBookWorkspace() else { return nil }
        let listing = try await workspace.coordinatedRead { url, checkCancellation in
            try ReaderBookFolder.listHomeBooks(in: url, checkCancellation: checkCancellation)
        }
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        return listing
    }

    struct ShelfCover: Sendable {
        let image: CGImage
        fileprivate let stamp: FileStamp?

        init(image: CGImage) {
            self.init(image: image, stamp: nil)
        }

        fileprivate init(image: CGImage, stamp: FileStamp?) {
            self.image = image
            self.stamp = stamp
        }
    }

    func shelfImage(for entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing,
                    cachedOnly: Bool = false) async throws -> CGImage? {
        try await shelfCover(for: entry, in: listing, cachedOnly: cachedOnly)?.image
    }

    func shelfCover(for entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing,
                    cachedOnly: Bool, displayed: ShelfCover? = nil) async throws -> ShelfCover? {
        let revision = partitionRevision
        guard let (source, grant) = try await coverSource(for: entry, in: listing),
              revision == partitionRevision, grant == nil || bookFolders[entry.location]?.grant == grant else { return nil }
        try Task.checkCancellation()
        let stamp = try FileStamp(source.url)
        // A visible card can outlive the shared image cache. Reuse it only after
        // resolving the current folder grant and checking the full file stamp.
        if let displayed, displayed.stamp == stamp { return displayed }
        guard let image = try await ReaderCoverCache.shared.image(source, format: entry.format, tier: .shelf,
                                                                  cachedOnly: cachedOnly),
              revision == partitionRevision, grant == nil || bookFolders[entry.location]?.grant == grant,
              try FileStamp(source.url) == stamp else { return nil }
        return ShelfCover(image: image, stamp: stamp)
    }

    func coverImage(for book: ReaderBook, tier: ReaderCoverTier, cachedOnly: Bool = false) async throws -> CGImage? {
        guard book.generation.isValid, !book.requiresPassword, book.pdfEncrypted != true else { return nil }
        let revision = partitionRevision
        let source: ReaderImportSource
        var binding: Data?
        var location: String?
        if let directSource {
            guard directFingerprint == book.id else { return nil }
            source = directSource
        } else if let linked = try linkedOriginal(for: book) {
            source = linked.source
            binding = linked.bookmark
            location = linked.location
        } else if let url = try managedOriginal(for: book) {
            source = ReaderImportSource(url)
        } else { return nil }
        let image = try await ReaderCoverCache.shared.image(source, format: book.format, tier: tier,
                                                             bytes: book.bytes, cachedOnly: cachedOnly)
        guard revision == partitionRevision else { return nil }
        if let location, bookFolders[location]?.bookmark != binding { return nil }
        return image
    }

    private func coverSource(for entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) async throws
        -> (source: ReaderImportSource, grant: UUID?)? {
        guard !entry.needsInspection, !entry.requiresDownload, let root = listing.root else { return nil }
        try Task.checkCancellation()
        let grant: UUID?
        let access: ReaderImportSource
        if let bookmark = entry.bookmark {
            guard let folder = try linkedBookFolder(entry.location), folder.bookmark == bookmark,
                  folder.siblingInbox == listing.siblingInbox else { return nil }
            grant = folder.grant
            access = folder.access
        } else {
            guard let workspace = try await localBookWorkspace() else { return nil }
            grant = nil
            access = workspace
        }
        guard access.url.resolvingSymlinksInPath() == root.resolvingSymlinksInPath(),
              let file = listing.url(for: entry), !ReaderBookFolder.placeholder(file) else { return nil }
        return (ReaderImportSource(file, folderAccess: access), grant)
    }

    func folderCoverPreview(for entry: ReaderBookFolder.Entry, in listing: ReaderBookFolder.Listing) async throws -> Data? {
        let revision = partitionRevision
        guard entry.format == .pdf || entry.format == .epub,
              let (source, grant) = try await coverSource(for: entry, in: listing) else { return nil }
        let file = source.url
        let stamp = try FileStamp(file)
        if let cached = folderCovers.object(forKey: file as NSURL), cached.grant == grant, cached.stamp == stamp {
            return cached.data
        }
        #if READER_LIBRARY_TESTS
        folderCoverReads += 1
        #endif
        let preview: Data? = try await source.coordinatedRead { url, checkCancellation in
            try checkCancellation()
            try ReaderBookFolder.validateFile(url)
            if entry.format == .epub {
                return EPUBImport.readCoverPreview(in: try EPUBPackage(file: url))
            }
            return PDFCatalogSource(url: url)?.cover.flatMap(Self.pdfCover)
        }
        try Task.checkCancellation()
        guard let preview, revision == partitionRevision,
              grant == nil || bookFolders[entry.location]?.grant == grant,
              try FileStamp(file) == stamp else { return nil }
        folderCovers.setObject(FolderCover(stamp: stamp, grant: grant, data: preview),
                               forKey: file as NSURL, cost: preview.count)
        return preview
    }

    func openLocalBookWorkspaceEntry(_ entry: ReaderBookFolder.Entry, from root: URL) async throws -> ReaderDirectBook {
        let partition = partitionRevision
        guard let workspace = try await localBookWorkspace(),
              workspace.url.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let url = try ReaderBookFolder.file(entry.relativePath, in: workspace.url)
        let book = try await openFolderFile(ReaderImportSource(url, folderAccess: workspace))
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        return book
    }

    func openBookFolderFile(_ entry: ReaderBookFolder.Entry) async throws -> ReaderDirectBook {
        guard let folder = try linkedBookFolder(entry.location), entry.bookmark == nil || entry.bookmark == folder.bookmark else {
            throw ReaderBookFolder.Failure.unavailable
        }
        let source = ReaderImportSource(try folder.file(entry.relativePath), folderAccess: folder.access)
        return try await openFolderFile(source)
    }

    private func openFolderFile(_ source: ReaderImportSource) async throws -> ReaderDirectBook {
        let partition = partitionRevision
        let storage = customRoot?.appending(path: "Direct Reading", directoryHint: .isDirectory)
        let book = try await Self.openDirect(source, storage: storage)
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        return book
    }

    // Local, disposable names only. Grants, file identities and download status never come from disk.
    private struct FolderNames: Codable {
        static let byteLimit = 8 * 1024 * 1024
        let source: Data
        let paths: [String]

        static func source(for folder: FolderAccess) throws -> Data {
            let roots = [folder.access.url.path, folder.siblingInbox?.path ?? ""]
            let digest = Data(SHA256.hash(data: folder.bookmark))
            return Data(SHA256.hash(data: digest + (try JSONEncoder().encode(roots))))
        }
    }

    func folderPreviewURL(_ location: String, _ scope: ReaderBookFolder.ListingScope) throws -> URL {
        // A snapshot actor has a fixed library root and no partition property.
        // Use the same account key for that actor and the shared settings actor.
        let library = try customRoot ?? root()
        let base = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let key = try JSONEncoder().encode([library.standardizedFileURL.path, location, scope.rawValue])
        let name = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        return base.appending(path: "Synomancer/FolderNames-v1", directoryHint: .isDirectory)
            .appending(path: name + ".json", directoryHint: .notDirectory)
    }

    private func discardFolderPreviews(location: String) {
        folderCovers.removeAllObjects()
        if let old = bookFolders.removeValue(forKey: location) {
            folderPreviews.removeAll { $0.grant == old.grant }
        }
        for scope in ReaderBookFolder.ListingScope.allCases {
            try? FileManager.default.removeItem(at: folderPreviewURL(location, scope))
        }
    }

    private func saveFolderNames(_ listing: ReaderBookFolder.Listing, folder: FolderAccess,
                                 scope: ReaderBookFolder.ListingScope) throws {
        let url = try folderPreviewURL(folder.location, scope)
        let names = try FolderNames(source: FolderNames.source(for: folder), paths: listing.entries.map(\.relativePath))
        let data = try JSONEncoder().encode(names)
        guard data.count <= FolderNames.byteLimit else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func folderRegistration(_ location: String, database: ReaderDatabase) throws -> (Bool, [String: String]) {
        let writable = try ReaderBookFolder.isInboxLocation(location)
            ? database.inboxEnabled() : database.categoryLocations().contains { $0.id == location && $0.writable }
        return (writable, writable ? try database.inboxPaths(pending: false) : [:])
    }

    // Only a display snapshot. Never use a previous grant or skip a fresh directory scan.
    func cachedBookFolderListing(location: String, scope: ReaderBookFolder.ListingScope) throws -> ReaderBookFolder.Listing? {
        guard let folder = try linkedBookFolder(location) else { return nil }
        if let preview = folderPreviews.first(where: { $0.grant == folder.grant && $0.scope == scope }) {
            return preview.listing
        }
        guard let url = try? folderPreviewURL(location, scope),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= FolderNames.byteLimit,
              let data = try? Data(contentsOf: url),
              let names = try? JSONDecoder().decode(FolderNames.self, from: data),
              names.source == (try FolderNames.source(for: folder)) else { return nil }
        let (writable, paths) = try folderRegistration(location, database: store())
        var listing = ReaderBookFolder.Listing(name: folder.access.url.lastPathComponent, entries: [],
                                               root: folder.access.url, siblingInbox: folder.siblingInbox, writable: writable)
        var seen = Set<String>()
        for path in names.paths {
            try Task.checkCancellation()
            guard !path.utf8.contains(0),
                  path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }),
                  let format = ReaderFormat(rawValue: (path as NSString).pathExtension.lowercased()),
                  seen.insert(path).inserted else { return nil }
            let entry = ReaderBookFolder.Entry(relativePath: path, format: format, bookmark: folder.bookmark,
                                               location: location, needsInspection: true,
                                               expectedFingerprint: paths[ReaderBookFolder.Reference(location, path).key])
            guard scope.includes(entry) else { return nil }
            listing.entries.append(entry)
        }
        return listing
    }

    func inspectBookFolderEntry(_ entry: ReaderBookFolder.Entry) async throws -> ReaderBookFolder.Entry {
        try Task.checkCancellation()
        guard entry.needsInspection else { return entry }
        guard let folder = bookFolders[entry.location], folder.bookmark == entry.bookmark else {
            throw ReaderBookFolder.Failure.unavailable
        }
        var result = entry
        result.needsInspection = false
        let file = try folder.file(entry.relativePath)
        result.requiresDownload = ReaderBookFolder.placeholder(file)
        guard !result.requiresDownload else { return result }
        let database = try store()
        let registered = try entry.expectedFingerprint.flatMap { try database.read(.book, id: $0, as: ReaderBook.self) }
        let locationKey = ReaderBookFolder.Reference(entry.location, entry.relativePath).key
        guard let registered, registered.removedAt == nil, try database.bookFolderPath(for: registered.generation) == locationKey else {
            result.expectedFingerprint = nil
            guard entry.location.isEmpty, try database.iCloudBookDirectoryBookmark() != nil,
                  let match = try await matchSharedBookFile(file, format: entry.format, folder: folder) else { return result }
            result.registered = true
            result.fingerprint = match.fingerprint
            result.identity = match.metadata.identity
            return result
        }

        let identity = try ReaderBookFolder.FileIdentity(file)
        let target = try activePDFWriteback(registered)?.output ?? ReaderFileIdentity(registered)
        guard identity.bytes == target.bytes else { return result }
        let stamp = try VerifiedFile(file, target)
        if mismatchedFiles[file] == stamp { return result }
        if !isVerified(file, stamp) {
            let source = ReaderImportSource(file, folderAccess: folder.access)
            let actual = try await source.coordinatedRead { url, check in
                guard try VerifiedFile(url, target) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
                return try Self.hashBookFile(url, checkCancellation: check).0
            }
            try Task.checkCancellation()
            guard bookFolders[entry.location]?.grant == folder.grant,
                  try VerifiedFile(file, target) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
            guard actual == target.fingerprint else {
                mismatchedFiles[file] = stamp
                return result
            }
            rememberVerification(file, stamp)
        }
        result.registered = true
        result.identity = stamp.metadata.identity
        result.fingerprint = registered.id
        return result
    }

    private func matchSharedBookFile(_ file: URL, format: ReaderFormat, folder: FolderAccess) async throws -> VerifiedFile? {
        let partition = partitionRevision
        let metadata = try FileStamp(file)
        guard try store().hasSharedBook(format: format, bytes: metadata.identity.bytes) else { return nil }
        let match: VerifiedFile
        if let previous = verifiedFiles[file], previous.metadata == metadata {
            match = previous
        } else {
            let source = ReaderImportSource(file, folderAccess: folder.access)
            match = try await source.coordinatedRead { url, check in
                guard try FileStamp(url) == metadata else { throw ReaderBookFolder.Failure.fileChanged }
                let (digest, bytes) = try Self.hashBookFile(url, checkCancellation: check)
                let verified = try VerifiedFile(url, .init(fingerprint: digest, bytes: bytes))
                guard verified.metadata == metadata else { throw ReaderBookFolder.Failure.fileChanged }
                return verified
            }
        }
        try Task.checkCancellation()
        guard partition == partitionRevision, bookFolders[folder.location]?.grant == folder.grant,
              try FileStamp(file) == match.metadata else { throw ReaderBookFolder.Failure.fileChanged }
        if verifiedFiles[file] != match { rememberVerification(file, match) }
        let database = try store()
        guard let book = try database.read(.book, id: match.fingerprint, as: ReaderBook.self),
              book.removedAt == nil, book.format == format, book.bytes == match.metadata.identity.bytes,
              try !database.isLocalBook(book.id) else { return nil }
        return match
    }

    func bookFolderListing(location: String = "", browsing scope: ReaderBookFolder.ListingScope? = nil) async throws -> ReaderBookFolder.Listing? {
        let partition = partitionRevision
        let database = try store()
        let unresolved = try recoverPublications()
        var moveIssues = [ReaderBookFolder.MoveIssue]()
        for move in try database.pendingMoves() {
            do { try completeMove(move, database: database) }
            catch is CancellationError { throw CancellationError() }
            catch {
                moveIssues.append(.init(operation: move.operation, message: move.source + " · " + error.localizedDescription))
            }
        }
        let pending = try database.inboxPaths(pending: true)
        for (key, fingerprint) in pending where key.hasPrefix("/") {
            let ref = try ReaderBookFolder.Reference(key: key)
            guard let format = ReaderFormat(rawValue: (ref.path as NSString).pathExtension.lowercased()),
                  let bookmark = try database.bookFolderBookmark(ref.location) else { continue }
            let entry = ReaderBookFolder.Entry(relativePath: ref.path, format: format, bookmark: bookmark, location: ref.location)
            // An offline category must not prevent browsing the main folder.
            _ = try? await openBookFolderEntry(entry, expected: fingerprint)
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        }
        guard let folder = try linkedBookFolder(location) else { return nil }
        let (writable, paths) = try folderRegistration(location, database: database)
        // Folder listings can contain thousands of unopened books. Only
        // resolve catalog records for entries with an existing save receipt.
        let saves = try root().appending(path: "PDF Saves")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: saves.path)) ?? []
        let candidates = Set(names.map { String($0.prefix(64)) }).intersection(paths.values)
        let written = try Dictionary(uniqueKeysWithValues: candidates.compactMap { id -> (String, String)? in
            guard let book = try database.read(.book, id: id, as: ReaderBook.self),
                  let saved = try pdfWriteback(book) else { return nil }
            return (id, saved.output.fingerprint)
        })
        var listing = try await folder.access.coordinatedRead { url, checkCancellation in
            var result = try ReaderBookFolder.list(in: url, siblingInbox: folder.siblingInbox,
                                                   browsing: scope, checkCancellation: checkCancellation)
            result.writable = writable
            for index in result.entries.indices {
                try checkCancellation()
                let entry = result.entries[index]
                result.entries[index].bookmark = folder.bookmark
                result.entries[index].location = location
                let id = paths[ReaderBookFolder.Reference(location, entry.relativePath).key]
                result.entries[index].expectedFingerprint = id
                if entry.needsInspection { continue }
                if !entry.requiresDownload, let id,
                   let file = try? ReaderBookFolder.file(entry.relativePath, in: url, siblingInbox: folder.siblingInbox) {
                    if let identity = try? ReaderBookFolder.FileIdentity(file),
                       let actual = try? Self.hashBookFile(file, checkCancellation: checkCancellation).0,
                       actual == id || actual == written[id],
                       (try? ReaderBookFolder.FileIdentity(file)) == identity {
                        result.entries[index].identity = identity
                        result.entries[index].registered = true
                        result.entries[index].fingerprint = id
                    }
                }
            }
            return result
        }
        try Task.checkCancellation()
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        guard try database.bookFolderBookmark(location) == folder.bookmark else { throw ReaderBookFolder.Failure.unavailable }
        listing.moveIssues = moveIssues
        listing.unresolved = unresolved
        // Only resume publications that reached the journaled target. Other external files wait for the user.
        if writable, location.isEmpty, !pending.isEmpty {
            try await resumeInboxPublications(&listing, pending: pending, folder: folder, partition: partition)
        }
        if let scope, bookFolders[location]?.grant == folder.grant {
            let previous = folderPreviews.first { $0.grant == folder.grant && $0.scope == scope }
            if previous?.listing.entries.elementsEqual(listing.entries, by: { $0.relativePath == $1.relativePath }) != true {
                try? saveFolderNames(listing, folder: folder, scope: scope)
            }
            folderPreviews.removeAll { $0.grant == folder.grant && $0.scope == scope }
            folderPreviews.insert(.init(grant: folder.grant, scope: scope, listing: listing), at: 0)
            if folderPreviews.count > 3 { folderPreviews.removeLast() }
        }
        return listing
    }

    private func resumeInboxPublications(_ listing: inout ReaderBookFolder.Listing, pending: [String: String],
                                         folder: FolderAccess, partition: UUID) async throws {
        for index in listing.entries.indices {
            let entry = listing.entries[index]
            guard entry.inInbox, !entry.requiresDownload, !entry.registered, let fingerprint = pending[entry.relativePath] else { continue }
            if entry.needsInspection, ReaderBookFolder.placeholder(try folder.file(entry.relativePath)) { continue }
            do {
                _ = try await openBookFolderEntry(entry, expected: fingerprint)
                listing.entries[index].needsInspection = false
                listing.entries[index].registered = true
                listing.entries[index].fingerprint = fingerprint
                listing.entries[index].expectedFingerprint = fingerprint
                let url = try folder.file(entry.relativePath)
                listing.entries[index].identity = try? ReaderBookFolder.FileIdentity(url)
            } catch ReaderBookFolder.Failure.fileChanged { continue }
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        }
    }

#if os(iOS)
    func moveOrTrashMyFiles(_ items: [MyFilesDiskEntry], destination: ReaderImportSource?) async throws {
        let partition = partitionRevision
        let urlOf: (URL) -> URL = { $0.resolvingSymlinksInPath().standardizedFileURL }
        let selected = Dictionary(uniqueKeysWithValues: items.map { (urlOf($0.id), $0) })
        let database = try store()
        let owners = try database.bookFolderOwners()
        var pending = Set(try database.inboxPaths(pending: true).keys)
        for move in try database.pendingMoves() {
            pending.insert(move.source)
            pending.insert(ReaderBookFolder.Reference(move.category, move.target).key)
        }
        let references = try Set(owners.keys).union(pending).map(ReaderBookFolder.Reference.init(key:))
        var linked: [URL: ReaderBookFolder.Entry] = [:]
        for (location, entries) in Dictionary(grouping: references, by: \.location) {
            guard let folder = try? linkedBookFolder(location) else { continue }
            for entry in entries {
                guard let url = try? folder.file(entry.path),
                      let item = selected[urlOf(url)] else { continue }
                guard !pending.contains(entry.key), destination != nil, let scope = owners[entry.key],
                      let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
                      book.generation == scope, book.removedAt == nil else {
                    throw ReaderFailure.storage(String(appLocalized: "Move or delete registered books from the library."))
                }
                guard let stamp = item.stamp, try FileStamp(url) == stamp else { throw ReaderBookFolder.Failure.fileChanged }
                linked[item.id] = .init(relativePath: entry.path, format: book.format, bookmark: folder.bookmark,
                                        location: location, registered: true, fingerprint: book.id, identity: stamp.identity)
            }
        }
        let target: ReaderBookFolder.Location?
        if !linked.isEmpty, let destination {
            let available = try bookFolderLocations() + [homeBookImportLocation()].compactMap { $0 }
            target = available.first { $0.writable && $0.destination.map(urlOf) == urlOf(destination.url) }
            guard target != nil else {
                throw ReaderFailure.storage(String(appLocalized: "Move or delete registered books from the library."))
            }
        } else {
            target = nil
        }
        defer { withExtendedLifetime(destination) {} }
        for item in items {
            try Task.checkCancellation()
            guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
            if let target, let entry = linked[item.id] {
                if item.id.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == target.destination.map(urlOf) {
                    continue
                }
                try await moveInboxBook(entry, to: target)
            } else if let destination {
                try MyFilesDiskOperations.move(item, to: destination.url)
            } else {
                try MyFilesDiskOperations.trash(item)
            }
        }
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
    }
#endif

    // The browser may still show a stale "unregistered" row after an external edit.
    // Resolve its current owner before allowing an implicit import to claim the path.
    func linkedOwner(for entry: ReaderBookFolder.Entry, inHomeFolder: Bool = false) throws -> ReaderBook? {
        let key = ReaderBookFolder.Reference(inHomeFolder ? ReaderBookFolder.home : entry.location, entry.relativePath).key
        let database = try store()
        guard let scope = try database.bookFolderOwners()[key],
              let book = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
              book.generation == scope, book.removedAt == nil else { return nil }
        return book
    }

    func openBookFolderEntry(_ entry: ReaderBookFolder.Entry, expected: String? = nil,
                             registerLocally: Bool = false) async throws -> ReaderBook {
        guard let book = try await openBookFolderEntry(entry, expected: expected, automaticHomeRegistration: false,
                                                      registerLocally: registerLocally)
        else { throw ReaderFailure.missingBook }
        return book
    }

    private func openBookFolderEntry(_ entry: ReaderBookFolder.Entry, expected: String?,
                                     automaticHomeRegistration: Bool, promoteLocalBook: Bool = false,
                                     registerLocally: Bool = false, uniqueRegistration: Bool = false) async throws -> ReaderBook? {
        guard let folder = try linkedBookFolder(entry.location) else { throw ReaderBookFolder.Failure.unavailable }
        let partition = partitionRevision
        guard entry.bookmark == nil || entry.bookmark == folder.bookmark else { throw ReaderBookFolder.Failure.unavailable }
        let original = try folder.file(entry.relativePath)
        if (try? original.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus) == .notDownloaded {
            guard expected == nil else { throw ReaderBookFolder.Failure.fileUnavailable }
            try Task.checkCancellation()
            try FileManager.default.startDownloadingUbiquitousItem(at: original)
        }
        let source = ReaderImportSource(original, folderAccess: folder.access)
        let (file, fingerprint, size) = try await source.coordinatedRead { url, checkCancellation in
            try ReaderBookFolder.validateFile(url)
            let (fingerprint, size) = try Self.hashBookFile(url, checkCancellation: checkCancellation)
            return (url, fingerprint, size)
        }
        defer { withExtendedLifetime(source) {} }
        guard partition == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        let key = ReaderBookFolder.Reference(entry.location, entry.relativePath).key
        let database = try store()
        if uniqueRegistration, let book = try existingBook(forRegistration: .init(fingerprint: fingerprint, bytes: size)) {
            throw ExistingRegistration(book: book)
        }
        if entry.format == .pdf, let scope = try database.bookFolderOwners()[key],
           let saved = try pdfWriteback(scope), saved.output == ReaderFileIdentity(fingerprint: fingerprint, bytes: size),
           expected == nil || expected == fingerprint || expected == scope.bookID {
            if var owner = try database.read(.book, id: scope.bookID, as: ReaderBook.self),
               owner.generation == scope, saved.original == ReaderFileIdentity(owner) {
                if owner.removedAt != nil {
                    guard !automaticHomeRegistration else { return nil }
                    owner.removedAt = nil
                    try database.save(owner, kind: .book, id: owner.id)
                }
                return owner
            }
            if automaticHomeRegistration, try database.isClosed(scope) { return nil }
        }
        if let expected, expected != fingerprint { throw ReaderBookFolder.Failure.fileChanged }
        do {
            return try await catalogBook(at: file, filename: entry.filename, fingerprint: fingerprint,
                                         size: size, partition: partition,
                                         linked: .init(bookmark: folder.bookmark, relativePath: entry.relativePath, location: entry.location),
                                         automaticHomeRegistration: automaticHomeRegistration,
                                         localOnly: registerLocally && defaultsToLocalBook(file), promoteLocalBook: promoteLocalBook,
                                         uniqueRegistration: uniqueRegistration)
        } catch ReaderFailure.missingBook where automaticHomeRegistration {
            return nil
        }
    }

    private func linkedBookFolder(_ location: String = "") throws -> FolderAccess? {
        guard let bookmark = try store().bookFolderBookmark(location) else {
            bookFolders[location] = nil
            return nil
        }
        guard let url = try? ReaderMarkdownWorkspace.resolve(bookmark) else { throw ReaderBookFolder.Failure.unavailable }
        // A bookmark can follow a category moved into the primary Inbox after setup.
        if !ReaderBookFolder.isInboxLocation(location), location != ReaderBookFolder.home, let primary = try store().bookFolderBookmark(),
           let root = try? ReaderMarkdownWorkspace.resolve(primary),
           ReaderBookFolder.conflictsWithInbox(url, primary: root, siblingInbox: try bookWorkspace().map(Self.siblingInboxURL(in:))) {
            bookFolders[location] = nil
            throw ReaderBookFolder.Failure.unavailable
        }
        if let cached = bookFolders[location], cached.bookmark == bookmark, cached.access.url == url { return cached }
        let workspace = location.isEmpty ? try bookWorkspace().map(ReaderImportSource.init) : nil
        let inbox: URL? = if location == ReaderBookFolder.localInbox {
            try Self.prepareSiblingInbox(in: url)
        } else {
            try workspace.map { try Self.prepareSiblingInbox(in: $0.url) }
        }
        let folder = FolderAccess(bookmark: bookmark, access: ReaderImportSource(url, folderAccess: workspace),
                                  location: location, siblingInbox: inbox)
        bookFolders[location] = folder
        return folder
    }

    private func linkedOriginal(for book: ReaderBook) throws -> (bookmark: Data, relativePath: String,
                                                                 source: ReaderImportSource, location: String)? {
        guard let key = try store().bookFolderPath(for: book.generation) else { return nil }
        let ref = try ReaderBookFolder.Reference(key: key)
        guard let folder = try linkedBookFolder(ref.location) else { return nil }
        let url = try folder.file(ref.path)
        return (folder.bookmark, ref.path, ReaderImportSource(url, folderAccess: folder.access), ref.location)
    }

    func linkMarkdownWorkspace(_ folder: URL) throws {
        let database = try store()
        let old = try database.markdownFolderBookmark().flatMap { try? ReaderMarkdownWorkspace.resolve($0) }
        let bookmark = try ReaderMarkdownWorkspace.makeBookmark(folder)
        try database.setMarkdownFolderBookmark(bookmark, keepFiles: old?.standardizedFileURL == folder.standardizedFileURL)
    }

    func unlinkMarkdownWorkspace() throws {
        try store().setMarkdownFolderBookmark(nil, keepFiles: true)
    }

    func reconcileMarkdownWorkspace() async throws -> ReaderMarkdownWorkspace.Result {
        guard let folder = try await markdownWorkspaceFolder() else { return .init() }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        return try ReaderMarkdownWorkspace.reconcile(in: folder, database: store())
    }

    func hasPendingPersonalNoteChanges() throws -> Bool {
        try store().hasPendingPersonalNoteChanges()
    }

    private func changeBook(_ id: String, expectedGeneration: Int? = nil, _ update: (inout ReaderBook) throws -> Void) throws {
        let database = try store()
        try database.transaction {
            guard var value = try database.read(.book, as: ReaderBook.self).first(where: { $0.id == id }) else { return }
            if let expectedGeneration, expectedGeneration != value.generation.number { return }
            let before = value
            try update(&value)
            if before != value { try database.save(value, kind: .book, id: id) }
        }
    }

    private func root() throws -> URL {
        let directory: URL
        if let customRoot {
            directory = customRoot
        } else if let partition {
            directory = try baseRoot().appending(path: "Accounts/\(partition)", directoryHint: .isDirectory)
        } else {
            directory = try baseRoot()
        }
        try FileManager.default.createDirectory(
            at: directory.appending(path: "Books", directoryHint: .isDirectory), withIntermediateDirectories: true)
        return directory
    }

    private func baseRoot() throws -> URL {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appending(path: "Synomancer/Reader", directoryHint: .isDirectory)
    }

    private func store() throws -> ReaderDatabase {
        if let database { return database }
        let root = try root()
        let value = try ReaderDatabase(url: root.appending(path: "Library.sqlite"))
        try value.migrateRetiredNoteRevisions()
        let originals = root.appending(path: "Books", directoryHint: .isDirectory)
        try value.migrateProtectedPDFRecords { book in
            Self.isEncryptedPDF(at: Self.fileURL(book, in: originals))
        }
        database = value
        return value
    }

    private static func isEncryptedPDF(at url: URL) -> Bool {
        guard FileManager.default.isReadableFile(atPath: url.path), let document = PDFCatalogSource(url: url) else { return false }
        return document.isEncrypted || document.isLocked
    }

    private static func fileURL(_ book: ReaderBook, in directory: URL) -> URL {
        directory.appending(path: book.generation.originalFilenameStem).appendingPathExtension(book.format.rawValue)
    }

    private static func pdfCover(_ page: PDFPageRef) -> Data? {
        pdfCover(page, tier: .preview)
    }

    fileprivate static func pdfCover(_ page: PDFPageRef, tier: ReaderCoverTier) -> Data? {
        let width = tier == .preview ? 144 : Int(tier.bounds.width)
        let height = tier == .preview ? 200 : width * 200 / 144
        do {
            var samples = Array(repeating: UInt8(255), count: 3 * width * height)
            if let contents = page.dictionary["Contents"], contents.kind != .null {
                PDFMetalDocument.installPageDrawing()
                let geometry = try PageGeometry(page)
                let scale = min(Double(width) / geometry.pageSize.width, Double(height) / geometry.pageSize.height)
                let w = max(1, Int((geometry.pageSize.width * scale).rounded()))
                let h = max(1, Int((geometry.pageSize.height * scale).rounded()))
                let pixels = try PDFPageRaster.snapshot(page, geometry: geometry, annotations: .omitted,
                                                        width: w, height: h)
                let (rgb, _) = try pixels.unassociatedSamples()
                let left = (width - w) / 2, top = (height - h) / 2
                for row in 0..<h {
                    let destination = 3 * ((top + row) * width + left)
                    let source = 3 * row * w
                    samples.replaceSubrange(destination..<(destination + 3 * w), with: rgb[source..<(source + 3 * w)])
                }
            }
            let data = try RasterPixels.jpeg(rgb: samples, width: width, height: height, quality: tier == .preview ? 0.72 : 0.90)
            return data.count <= tier.byteLimit ? data : nil
        } catch { return nil }
    }

    private static func copyAndHash(source: URL, destination: URL,
                                    checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> (String, Int64) {
        let descriptor = try destination.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
            let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return descriptor
        }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? output.close() }
        let result = try hashBookFile(source, copyingTo: output, checkCancellation: checkCancellation)
        try output.synchronize()
        return result
    }

    static func hashBookFile(_ source: URL, copyingTo output: FileHandle? = nil,
                                     checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> (String, Int64) {
        #if READER_LIBRARY_TESTS
        verificationHashCount.withLock { $0 += 1 }
        #endif
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        return try hashBookStream(input, copyingTo: output, checkCancellation: checkCancellation)
    }

    private static func hashBookStream(_ input: FileHandle, copyingTo output: FileHandle?,
                                       checkCancellation: () throws -> Void) throws -> (String, Int64) {
        var hash = SHA256()
        var size: Int64 = 0
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            try checkCancellation()
            size += Int64(block.count)
            guard size <= maximumBookSize else { throw ReaderFailure.oversizedBook }
            hash.update(data: block)
            try output?.write(contentsOf: block)
        }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), size)
    }

    static func detectFormat(_ url: URL, size: Int64) throws -> ReaderFormat {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 1024) ?? Data()
        if header.starts(with: "%PDF-".utf8) { return .pdf }
        if header.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            guard header.count >= 58, header[8] == 0, header[9] == 0, header[26] == 8, header[27] == 0,
                  header[28] == 0, header[29] == 0, header[30..<58] == Data("mimetypeapplication/epub+zip".utf8)
            else { throw ReaderFailure.invalidFormat }
            return .epub
        }
        if header.count >= 68, header[60..<68] == Data("BOOKMOBI".utf8) {
            guard header.count >= 86 else { throw ReaderFailure.damagedKindleBook }
            let count = (Int(header[76]) << 8) | Int(header[77])
            let endOfTable = UInt64(78 + count * 8)
            let offset = header[78..<82].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard count > 1, size >= 40, offset >= endOfTable, offset <= UInt64(size - 40) else {
                throw ReaderFailure.damagedKindleBook
            }
            try file.seek(toOffset: offset)
            let mobi = try file.read(upToCount: 40) ?? Data()
            guard mobi.count == 40, mobi[16..<20] == Data("MOBI".utf8) else { throw ReaderFailure.damagedKindleBook }
            guard mobi[12] == 0 && mobi[13] == 0 else { throw ReaderFailure.protectedBook }
            let version = mobi[36..<40].reduce(UInt32(0), { ($0 << 8) | UInt32($1) })
            switch version {
            case 1...7: return .mobi
            case 8: return .azw3
            default: throw ReaderFailure.unsupportedKindleVersion
            }
        }
        if header.range(of: Data("%PDF-".utf8)) != nil { return .pdf }
        throw ReaderFailure.invalidFormat
    }
}

extension Notification.Name {
    static let readerLibraryChanged = Self("Synomancer.readerLibraryChanged")
}

extension ReaderLibrary {
    func knowledgeDatabase(_ scope: UUID) throws -> ReaderDatabase {
        guard scope == partitionRevision else { throw ReaderFailure.cloudAccountChanged }
        return try store()
    }

    private func paraTitles(_ db: ReaderDatabase) throws -> [ReaderPARA.Member: String] {
        var titles = [ReaderPARA.Member: String]()
        for book in try db.read(.book, as: ReaderBook.self) where book.removedAt == nil {
            guard !book.requiresPassword, book.pdfEncrypted != true else { continue }
            titles[.book(book.generation)] = book.title
        }
        for note in try personalNotes() where !note.current.isPrivate && note.versions.count == 1 {
            titles[.note(note.id)] = note.displayTitle
        }
        for base in try db.knowledgeBases() { titles[.knowledge(base.id)] = base.name }
        return titles
    }

    func paraCatalog(scope: UUID) throws -> ReaderPARA.Catalog {
        let db = try knowledgeDatabase(scope)
        return try db.transaction {
            try Task.checkCancellation()
            return try .init(scope: scope, groups: db.paraGroups(), titles: paraTitles(db))
        }
    }

    func paraDestination(scope: UUID, member: ReaderPARA.Member) throws -> ReaderPARA.Destination {
        let db = try knowledgeDatabase(scope)
        switch member {
        case .book(let generation):
            if let book = try db.read(.book, id: generation.bookID, as: ReaderBook.self),
               book.generation == generation, book.removedAt == nil,
               !book.requiresPassword, book.pdfEncrypted != true { return .book(book) }
        case .note(let id):
            if try personalNotes().contains(where: { $0.id == id && !$0.current.isPrivate && $0.versions.count == 1 }) {
                return .note(id)
            }
        case .knowledge(let id):
            if let base = try db.knowledgeBases().first(where: { $0.id == id }) { return .knowledge(base) }
        }
        throw ReaderKnowledgeError("资料已移除、存在版本冲突或当前不可访问。")
    }

    private func canReusePARA(_ member: ReaderPARA.Member, titles: [ReaderPARA.Member: String]) throws -> Bool {
        try Task.checkCancellation()
        guard titles[member] != nil else { return false }
        guard case .book(let generation) = member else { return true }
        do {
            let file = try readableDocument(generation.bookID, generation: generation.number)
            try validateFolderEdition(file.book)
            return true
        } catch is CancellationError { throw CancellationError() }
        catch { return false }
    }

    func projectManifest(scope: UUID, project: ReaderPARA.Group) throws -> ReaderPARA.Manifest {
        let catalog = try paraCatalog(scope: scope)
        guard project.details.category == .project, catalog.groups.contains(project) else {
            throw ReaderKnowledgeError("项目已变化，请刷新后重新预览清单。")
        }
        // Hashing large books must not hold the SQLite writer lock.
        let members = try project.members.enumerated().map { index, member in
            let available = try canReusePARA(member, titles: catalog.titles)
            return ReaderPARA.Manifest.Entry(position: index + 1, key: available ? member.key : nil,
                title: available ? catalog.titles[member] : nil, available: available)
        }
        let latest = try paraCatalog(scope: scope)
        guard latest.groups.contains(project), project.members.allSatisfy({ latest.titles[$0] == catalog.titles[$0] })
        else { throw ReaderKnowledgeError("项目或材料已变化，请刷新后重新预览清单。") }
        return ReaderPARA.Manifest(project: project.details, members: members)
    }

    func exportProjectManifest(scope: UUID, project: ReaderPARA.Group, preview: ReaderPARA.Manifest) throws -> Data {
        let current = try projectManifest(scope: scope, project: project)
        guard current == preview else { throw ReaderKnowledgeError("材料清单已变化，请重新预览后导出。") }
        try Task.checkCancellation()
        return try current.json()
    }

    @discardableResult
    func addBooksToPARA(_ books: [ReaderBookGeneration], scope: UUID, category: ReaderPARA.Category,
                        groupID: UUID?, name: String) throws -> ReaderPARA.Group {
        guard !books.isEmpty else { throw ReaderFailure.missingBook }
        let db = try knowledgeDatabase(scope)
        var group: ReaderPARA.Group
        if let groupID {
            guard let current = try db.paraGroups().first(where: { $0.id == groupID }),
                  current.details.category == category, current.details.name == name, !current.details.archived else {
                throw ReaderKnowledgeError("分组已变化，请刷新后重试。")
            }
            group = current
        } else {
            group = .init(details: .init(id: UUID(), category: category, name: name))
        }
        let expected = groupID == nil ? nil : group.details.version
        var existing = Set(group.members)
        let additions = books.map(ReaderPARA.Member.book).filter { existing.insert($0).inserted }
        guard !additions.isEmpty else { return group }
        group.members.append(contentsOf: additions)
        return try savePARA(scope: scope, group: group, expected: expected)
    }

    @discardableResult
    func savePARA(scope: UUID, group: ReaderPARA.Group, expected: UUID?,
                  origins: [ReaderPARA.Member: ReaderPARA.ArchiveOrigin] = [:]) throws -> ReaderPARA.Group {
        let db = try knowledgeDatabase(scope)
        let result: ReaderPARA.Group = try db.transaction {
            var saved = group
            saved.details.name = group.details.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !saved.details.name.isEmpty, saved.details.name.utf8.count <= 240,
                  [group.details.goal, group.details.completion, group.details.nextStep].allSatisfy({ $0.utf8.count <= 4096 })
            else { throw ReaderKnowledgeError("请输入分组名称，并检查名称和项目说明的长度。") }
            let groups = try db.paraGroups()
            let current = groups.first { $0.id == group.id }
            guard expected == current?.details.version else { throw ReaderKnowledgeError("分组已变化，请刷新后重试。") }
            var seen = Set<ReaderPARA.Member>()
            saved.members = group.members.filter { seen.insert($0).inserted }
            if let current, current.details.archived || saved.details.archived {
                var transition = current
                transition.details.archived = !current.details.archived
                guard saved == transition else { throw ReaderKnowledgeError("请先恢复归档分组，再修改内容。") }
            }
            let added = seen.subtracting(current?.members ?? [])
            if !added.isEmpty {
                let available = try paraTitles(db)
                guard added.allSatisfy({ available[$0] != nil }) else { throw ReaderKnowledgeError("有资料已不可用，请刷新后重新选择。") }
                for member in added {
                    guard let origin = origins[member] else { continue }
                    guard let archive = groups.first(where: { $0.id == origin.groupID }),
                          archive.details.archived, archive.details.version == origin.version,
                          archive.members.contains(member), try canReusePARA(member, titles: available) else {
                        throw ReaderKnowledgeError("归档或材料已变化，请返回刷新后重新选择。")
                    }
                }
            }
            saved.details.version = UUID()
            saved.details.updated = .now
            try Task.checkCancellation()
            try db.writePARA(saved)
            return saved
        }
        NotificationCenter.default.post(name: .readerOrganizationChanged, object: nil)
        return result
    }

    func assemblyNotes(scope: UUID, project: ReaderPARA.Group, includeArchives: Bool = false, includeProjects: Bool = false) throws -> [ReaderPersonalNote] {
        let db = try knowledgeDatabase(scope)
        guard project.details.category == .project, !project.details.archived,
              try db.paraGroups().contains(project) else { throw ReaderKnowledgeError("项目已改变，请重新打开。") }
        let notes = Dictionary(uniqueKeysWithValues: try personalNotes().map { ($0.id, $0) })
        var members = project.members
        if includeArchives || includeProjects {
            var seen = Set(members)
            for group in try db.paraGroups() where group.details.archived ? includeArchives :
                (includeProjects && group.details.category == .project) {
                for member in group.members where seen.insert(member).inserted { members.append(member) }
            }
        }
        return members.compactMap { member in
            guard case .note(let id) = member, let note = notes[id], note.versions.count == 1,
                  !note.current.isPrivate else { return nil }
            return note
        }
    }

    func previewAssembly(scope: UUID, draft: ReaderAssembly) throws -> ReaderAssembly.Preview {
        let notes = try assemblyNotes(scope: scope, project: draft.project)
        let parent = notes.first { $0.id == draft.target }?.current
        guard draft.target == parent?.noteID else { throw ReaderNoteError.versionsChanged }
        let title = parent?.title ?? draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (parent != nil || !title.isEmpty), (1...64).contains(draft.parts.count) else {
            throw ReaderKnowledgeError("请填写草稿标题并选择 1 至 64 个段落。")
        }
        if let parent, let line = ReaderAIAnswer.unclosedCodeFence(in: parent.markdown) {
            throw ReaderAIAnswer.InsertionError.openCodeFence(line: line)
        }
        func literal(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline).joined(separator: " ").reduce(into: "") { result, c in
                if c.isASCII, c.isPunctuation || c.isSymbol { result.append("\\") }
                result.append(c)
            }
        }
        var data = parent?.source ?? Data("---\nsynomancer-kind: draft\nproject-id: \(draft.project.id)\n---\n\n# \(literal(title))".utf8)
        var added = [ReaderAssembly.Source]()
        let sources = try assemblyNotes(scope: scope, project: draft.project, includeArchives: draft.includeArchives, includeProjects: draft.includeProjects)
        for part in draft.parts {
            try Task.checkCancellation()
            guard let note = sources.first(where: { $0.id == part.noteID }), note.current.id == part.revision,
                  note.current.blocks.indices.contains(part.block) else { throw ReaderNoteError.versionsChanged }
            let evidence = try noteEvidence(note, index: part.block)
            let label = "\(literal(note.displayTitle)) · \(evidence.citation.target.label) · 修订 \(part.revision.uuidString.prefix(12)) · \(part.id.uuidString.prefix(8))"
            let body = evidence.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .map { "> " + literal(String($0)) }.joined(separator: "\n")
            data.append(Data("\n\n".utf8))
            if !part.heading.isEmpty { data.append(Data("## \(literal(part.heading))\n\n".utf8)) }
            let start = data.count
            data.append(Data("\(body)\n\n\(ReaderAssembly.Source.marker)\(label)".utf8))
            guard data.count <= ReaderNoteRevision.maximumBodyBytes else { throw ReaderNoteError.bodyTooLarge(data.count) }
            let range = start..<data.count
            let digest = try ReaderAssembly.Source.checksum(data[range], id: part.id, citation: evidence.citation, label: label)
            added.append(.init(id: part.id, label: label, citation: evidence.citation, bytes: range, digest: digest))
        }
        let operation = UUID()
        let revision = try ReaderNoteRevision(id: operation, noteID: draft.target ?? operation, parents: parent.map { [$0] } ?? [],
                                               title: title, source: data, assembly: added)
        _ = try revision.encodedForStorage()
        for source in added { _ = try checkAssemblySource(source, in: revision) }
        return .init(project: draft.project, revision: revision, added: added, includeArchives: draft.includeArchives, includeProjects: draft.includeProjects)
    }

    private func checkAssemblySource(_ source: ReaderAssembly.Source, in revision: ReaderNoteRevision) throws -> ReaderCitedNote {
        guard source.passage(in: revision.source) != nil else { throw ReaderNoteError.invalidExcerpt }
        let cited = try citedNote(for: source.citation.target)
        try validateWritingSources(cited.revision, within: cited.sourceBytes)
        return cited
    }

    func recoverAssemblySources(noteID: UUID, baseID: UUID) throws -> ReaderNoteRevision {
        let db = try store()
        return try db.transaction {
            let base = try currentSourceNote(noteID: noteID, revisionID: baseID)
            guard !base.isPrivate, try db.hasActiveNote(noteID, publicOnly: true) else {
                throw ReaderNoteError.unavailable
            }
            var sources = base.assemblySources ?? []
            let valid = sources.filter { $0.passage(in: base.source) != nil }
            let retained = Set(valid.map(\.id))
            var candidates = [UUID: ReaderAssembly.Source]()
            var ambiguous = Set<UUID>()
            var pending = base.parents
            var visited = Set<UUID>()
            // Only the same note's ancestors can supply a missing association.
            while let id = pending.popLast() {
                try Task.checkCancellation()
                guard visited.insert(id).inserted,
                      let prior = try db.read(.noteRevision, id: id.uuidString, as: ReaderNoteRevision.self),
                      prior.noteID == noteID, !prior.isPrivate else { continue }
                pending.append(contentsOf: prior.parents)
                for source in prior.assemblySources ?? [] where !retained.contains(source.id) {
                    let candidate = source.relocated(from: prior.source, to: base.source)
                    guard let bytes = candidate.bytes,
                          !valid.contains(where: { $0.bytes?.overlaps(bytes) == true }) else { continue }
                    if let previous = candidates[source.id], previous != candidate {
                        ambiguous.insert(source.id)
                    }
                    candidates[source.id] = candidate
                }
            }
            var recovered = 0
            for candidate in candidates.values where !ambiguous.contains(candidate.id) {
                guard let bytes = candidate.bytes,
                      !candidates.values.contains(where: { $0.id != candidate.id && $0.bytes?.overlaps(bytes) == true })
                else { continue }
                do { _ = try checkAssemblySource(candidate, in: base) }
                catch is CancellationError { throw CancellationError() }
                catch { continue }
                sources.removeAll { $0.id == candidate.id }
                sources.append(candidate)
                recovered += 1
            }
            guard recovered > 0 else {
                throw ReaderKnowledgeError("未找到能唯一定位且可访问的历史出处。请检查原文、重复段落或同步状态。")
            }
            sources.sort { ($0.bytes?.lowerBound ?? Int.max) < ($1.bytes?.lowerBound ?? Int.max) }
            let revision = try ReaderNoteRevision(noteID: noteID, parents: [base], title: base.title,
                                                  source: base.source, restoringAssembly: sources)
            try Task.checkCancellation()
            try saveNoteRevision(revision, in: db)
            return revision
        }
    }

    func assemblyChecklist(_ revision: ReaderNoteRevision) throws -> [String] {
        let notes = try personalNotes()
        var lines = [String]()
        for source in revision.assemblySources ?? [] {
            guard source.passage(in: revision.source) != nil else {
                lines.append("待核对 · " + source.label)
                continue
            }
            do {
                let old = try checkAssemblySource(source, in: revision).revision
                guard let note = notes.first(where: { $0.id == old.noteID }), !note.current.isPrivate else {
                    throw ReaderNoteError.unavailable
                }
                lines.append((note.current.id == old.id ? "可核对 · " : "有新版本 · ") + source.label)
            } catch { lines.append("不可访问 · \(source.label) · \(error.localizedDescription)") }
        }
        if revision.hasUnmappedAssembly { lines.append("待核对 · 正文中的出处缺少唯一映射。") }
        return lines
    }

    func saveAssembly(scope: UUID, preview: ReaderAssembly.Preview, acceptHistorical: Bool = false) throws -> ReaderNoteRevision {
        let db = try knowledgeDatabase(scope)
        let revision = preview.revision
        return try db.transaction {
            try Task.checkCancellation()
            if let saved = try db.read(.noteRevision, id: revision.id.uuidString, as: ReaderNoteRevision.self) {
                guard saved.noteID == revision.noteID, saved.source == revision.source, saved.parents == revision.parents,
                      saved.assemblySources == revision.assemblySources, try db.notePhase(saved.noteID) == .active
                else { throw ReaderNoteError.versionsChanged }
                return saved
            }
            let notes = try assemblyNotes(scope: scope, project: preview.project)
            guard try !db.hasRecordHistory(.noteRevision, id: revision.id.uuidString),
                  try db.notePhase(revision.noteID) == .active else { throw ReaderNoteError.versionsChanged }
            if !revision.parents.isEmpty {
                guard let parent = notes.first(where: { $0.id == revision.noteID }), [parent.current.id] == revision.parents
                else { throw ReaderKnowledgeError("目标已改变，请返回重新预览或另存为新草稿。") }
            }
            let sources = try assemblyNotes(scope: scope, project: preview.project, includeArchives: preview.includeArchives, includeProjects: preview.includeProjects)
            for source in preview.added {
                let old = try checkAssemblySource(source, in: revision).revision
                guard let note = sources.first(where: { $0.id == old.noteID }) else { throw ReaderNoteError.unavailable }
                if note.current.id != old.id && !acceptHistorical { throw ReaderAssembly.Changed() }
            }
            try saveNoteRevision(revision, in: db)
            if revision.parents.isEmpty {
                var project = preview.project
                project.members.append(.note(revision.noteID))
                project.details.version = UUID()
                project.details.updated = .now
                try db.writePARA(project)
            }
            try Task.checkCancellation()
            return revision
        }
    }

    func comparisonMaterials(scope: UUID, project: ReaderPARA.Group) throws -> [ReaderComparison.Material] {
        let db = try knowledgeDatabase(scope)
        guard !project.details.archived, project.details.category == .project,
              try db.paraGroups().contains(project) else { throw ReaderKnowledgeError("项目已变化，请刷新后重新选择。") }
        let titles = try paraTitles(db)
        let bases = try db.knowledgeBases()
        var choices = [ReaderComparison.Material]()
        for member in project.members {
            guard let title = titles[member] else { continue }
            if case .knowledge(let id) = member {
                guard let base = bases.first(where: { $0.id == id }) else { continue }
                for entry in base.entries {
                    let source: ReaderPARA.Member
                    switch entry.member {
                    case .web(let page):
                        guard let snapshot = try? db.snapshot(page) else { continue }
                        choices.append(.init(member: .knowledge(id), title: "\(title) / \(snapshot.title)",
                                             base: id, baseRevision: base.revision, web: page))
                        continue
                    case .book(let key, let generation): source = .book(.init(bookID: key, number: generation))
                    case .note(let id): source = .note(id)
                    }
                    if let label = titles[source] {
                        choices.append(.init(member: source, title: "\(title) / \(label)", base: id, baseRevision: base.revision))
                    }
                }
            } else {
                choices.append(.init(member: member, title: title))
            }
        }
        return choices
    }

    func comparisonMatches(scope: UUID, project: ReaderPARA.Group, query: String) throws -> [ReaderComparison.Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let materials = try comparisonMaterials(scope: scope, project: project)
        let notes = Dictionary(uniqueKeysWithValues: try personalNotes().map { ($0.id, $0) })
        var matches = [ReaderComparison.Row]()
        let bases = try knowledgeDatabase(scope).knowledgeBases()
        let allowed = Set(materials.compactMap(\.base))
        for base in bases where allowed.contains(base.id) {
            for hit in try searchKnowledge(scope: scope, base: base, query: text).hits {
                if case .web(let page) = hit.reference.entry.member,
                   let material = materials.first(where: { $0.base == base.id && $0.web == page }),
                   case .web = try? knowledgeLocation(scope: scope, hit: hit) {
                    matches.append(.init(material: material, hit: hit))
                    if matches.count == 30 { return matches }
                    continue
                }
                guard case .book(let key, let number) = hit.reference.entry.member,
                      let material = materials.first(where: { $0.base == base.id && $0.member == .book(.init(bookID: key, number: number)) })
                else { continue }
                var row = ReaderComparison.Row(material: material, unit: hit.reference.unit + 1,
                                               paragraph: hit.reference.passage + 1, hit: hit)
                guard let evidence = try? comparisonPassage(row) else { continue }
                row.evidence = evidence
                matches.append(row)
                if matches.count == 30 { return matches }
            }
        }
        for material in materials {
            try Task.checkCancellation()
            if case .book(let generation) = material.member, material.base == nil,
               let file = try? readableDocument(generation.bookID, generation: generation.number) {
                let hits = try searchIndexedText(text, in: file.document, unit: nil, limit: 30, firstInPassage: true)
                for hit in hits {
                    var row = ReaderComparison.Row(material: material, unit: hit.unit + 1, paragraph: hit.passage + 1,
                                                    indexed: hit)
                    guard let evidence = try? comparisonPassage(row) else { continue }
                    row.evidence = evidence
                    matches.append(row)
                    if matches.count == 30 { return matches }
                }
            }
            guard case .note(let id) = material.member, let note = notes[id],
                  note.versions.count == 1, !note.current.isPrivate else { continue }
            for index in note.current.blocks.indices {
                try Task.checkCancellation()
                let block = note.current.blocks[index]
                guard String(decoding: note.current.source[block.start..<block.end], as: UTF8.self).localizedStandardContains(text),
                      let evidence = try? noteEvidence(note, index: index), evidence.text.localizedStandardContains(text) else { continue }
                matches.append(.init(material: material, unit: index + 1, evidence: evidence))
                if matches.count == 30 { return matches }
            }
        }
        return matches
    }

    func comparisonEvidence(scope: UUID, project: ReaderPARA.Group,
                            row: ReaderComparison.Row) throws -> ReaderComparison.Evidence {
        guard try comparisonMaterials(scope: scope, project: project).contains(row.material)
        else { throw ReaderKnowledgeError("材料或知识库范围已变化。") }
        return try comparisonPassage(row)
    }

    private func noteEvidence(_ note: ReaderPersonalNote, index: Int) throws -> ReaderComparison.Evidence {
        let id = note.id
        let revision = note.current
        let block = revision.blocks[index]
        try validateWritingSources(revision, within: block.start..<block.end)
        let text = String(decoding: revision.source[block.start..<block.end], as: UTF8.self)
        let anchor = ReaderAINoteAnchor(noteID: id, revisionID: revision.id, revisionDigest: revision.sourceDigest,
                                        blockID: block.id, blockBytes: 0..<(block.end - block.start))
        let target = ReaderAICitationTarget(label: "段落 \(index + 1)", anchor: .note(anchor), text: text)
        guard target.isValid else { throw ReaderNoteError.unavailable }
        return .init(citation: .init(source: .note(id), target: target), revision: revision.id.uuidString, text: text)
    }

    private func comparisonPassage(_ row: ReaderComparison.Row) throws -> ReaderComparison.Evidence {
        let unavailable = ReaderKnowledgeError("无法核验此位置。请检查页码、章节、段落或复制权限。")
        guard row.unit > 0, row.paragraph > 0 else { throw unavailable }
        let index = row.unit - 1
        switch row.material.member {
        case .note(let id):
            guard let note = try personalNotes().first(where: { $0.id == id }),
                  note.versions.count == 1, !note.current.isPrivate,
                  note.current.blocks.indices.contains(index) else { throw unavailable }
            return try noteEvidence(note, index: index)
        case .book(let generation):
            let file = try readableDocument(generation.bookID, generation: generation.number)
            try validateFolderEdition(file.book)
            let fingerprint = file.document.fingerprint
            if let hit = row.hit {
                guard row.material.base == hit.reference.base, row.unit == hit.reference.unit + 1,
                      row.paragraph == hit.reference.passage + 1,
                      case .book(_, let citation) = try knowledgeLocation(scope: partitionRevision, hit: hit),
                      citation.source.bookScope == generation else { throw unavailable }
                return .init(citation: citation, revision: hit.reference.revision, text: hit.text, partial: true)
            }
            if let hit = row.indexed {
                guard hit.unit == index, hit.passage + 1 == row.paragraph else { throw unavailable }
                let target: ReaderAICitationTarget
                let quote: String
                if file.document.format == .pdf {
                    let pdf = try ReaderCitedPDFSource(file: file.url, fingerprint: fingerprint, pages: file.pages)
                    guard let part = try pdf.indexedPassage(hit, context: true),
                          let citation = part.citation else { throw unavailable }
                    target = citation
                    quote = part.text
                } else {
                    let publication = try EPUBPackage.openReflow(file: file.url, format: file.document.format)
                    guard publication.spine.indices.contains(index) else { throw unavailable }
                    let chapter = try publication.chapter(at: index)
                    guard case .body(let range) = chapter.searchTarget(for: hit),
                          let location = EBookAnchor.location(in: chapter, range: range, revision: fingerprint,
                              spineID: publication.spine[index].resource.id, sectionCount: publication.spine.count) else { throw unavailable }
                    quote = (chapter.text.string as NSString).substring(with: NSRange(range))
                    target = .init(label: "章节 \(row.unit) · 段落 \(row.paragraph)", anchor: .reflow(location), text: quote)
                }
                let revision = file.book.pdfRevisionID ?? file.book.epubRevisionID
                guard target.isValid else { throw unavailable }
                return .init(citation: .init(source: .book(generation, revision: revision?.lowercased()), target: target),
                             revision: revision ?? fingerprint, text: quote, partial: true)
            }
            let passage: ReaderAICurrentText?
            switch file.document.format {
            case .pdf:
                do {
                    let source = try ReaderCitedPDFSource(file: file.url, fingerprint: fingerprint, pages: file.pages)
                    passage = try source.currentText(at: index)
                } catch is CancellationError { throw CancellationError() }
                catch { throw unavailable }
            case .epub:
                let package = try EPUBPackage(file: file.url)
                guard package.spine.indices.contains(index) else { throw unavailable }
                let chapter = try package.chapter(at: index)
                guard chapter.text.paragraphs.indices.contains(row.paragraph - 1) else { throw unavailable }
                let range = chapter.text.paragraphs[row.paragraph - 1]
                passage = ReaderAICurrentText.reflow(in: chapter, within: range, at: range.lowerBound,
                    revision: fingerprint, spineID: package.spine[index].resource.id, sectionCount: package.spine.count,
                    label: "章节 \(row.unit) · 段落 \(row.paragraph)")
            default: throw ReaderKnowledgeError("请使用 PDF、EPUB 或已保存的摘录笔记。")
            }
            guard let passage, let target = passage.passage.citation, target.isValid else { throw unavailable }
            let revision = file.book.pdfRevisionID ?? file.book.epubRevisionID
            let source = ReaderAIConversationSource.book(generation, revision: revision?.lowercased())
            return .init(citation: .init(source: source, target: target), revision: revision ?? fingerprint,
                         text: passage.passage.text, partial: passage.scope.isPartial)
        case .knowledge: throw unavailable
        }
    }

    func saveComparison(scope: UUID, draft: ReaderComparison) throws -> ReaderNoteRevision {
        let db = try knowledgeDatabase(scope)
        let title = draft.question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, draft.rows.count <= 64 else { throw ReaderKnowledgeError("请填写问题，每篇最多 64 行。") }
        let rendered = draft.render()
        if let line = ReaderAIAnswer.unclosedCodeFence(in: draft.judgment) {
            throw ReaderAIAnswer.InsertionError.openCodeFence(line: line)
        }
        return try db.transaction {
            let id = draft.operation
            if let saved = try db.read(.noteRevision, id: id.uuidString, as: ReaderNoteRevision.self) {
                guard saved.noteID == id, saved.title == title, saved.source == rendered.source,
                      saved.comparisonSources == rendered.references, try db.notePhase(id) == .active
                else { throw ReaderNoteError.versionsChanged }
                return saved
            }
            let allowed = Set(try comparisonMaterials(scope: scope, project: draft.project))
            for row in draft.rows {
                try Task.checkCancellation()
                guard allowed.contains(row.material) else { throw ReaderKnowledgeError("来源或知识库成员已变化，请重新选择。") }
                if let page = row.material.web {
                    guard row.evidence == nil, let hit = row.hit, hit.reference.base == row.material.base,
                          hit.reference.entry.member == .web(page),
                          case .web = try knowledgeLocation(scope: scope, hit: hit) else { throw ReaderNoteError.versionsChanged }
                } else if let evidence = row.evidence {
                    guard try comparisonPassage(row) == evidence else { throw ReaderNoteError.versionsChanged }
                } else if row.status.needsEvidence || !row.wording.isEmpty || !row.answer.isEmpty {
                    throw ReaderKnowledgeError("请先核验原文，再填写作者原词、回答或分歧。")
                }
            }
            guard try !db.hasRecordHistory(.noteRevision, id: id.uuidString), try db.notePhase(id) == .active else { throw ReaderNoteError.versionsChanged }
            let embeds = try automaticNoteEmbeds(in: rendered.source, noteID: id, privateNote: false, database: db)
            let revision = try ReaderNoteRevision(id: id, noteID: id, parents: [], title: title, source: rendered.source,
                                                  embedding: embeds, comparison: rendered.references)
            try saveNoteRevision(revision, in: db)
            let links = draft.rows.enumerated().compactMap { index, row -> ReaderKnowledgeQuestion.Link? in
                guard row.material.web != nil, let hit = row.hit else { return nil }
                let bytes = Data(hit.text.utf8)
                return .init(number: index + 1, reference: hit.reference, match: hit.matchRange,
                             normalizedQuery: hit.normalizedQuery, length: bytes.count,
                             digest: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            }
            if !links.isEmpty {
                let set = ReaderKnowledgeQuestion.NoteSources(id: revision.id, size: revision.source.count,
                                                              digest: Data(SHA256.hash(data: revision.source)), links: links)
                try db.putKnowledgeState("citations." + id.uuidString, [set])
            }
            var project = draft.project
            project.members.append(.note(id))
            project.details.version = UUID()
            project.details.updated = .now
            try db.writePARA(project)
            try Task.checkCancellation()
            return revision
        }
    }

    func saveWebEvidence(scope: UUID, base: ReaderKnowledgeBase, page: ReaderWebSnapshot) throws -> ReaderKnowledgeBase {
        let db = try knowledgeDatabase(scope)
        return try db.transaction {
            guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeError("知识库已变化，请刷新。") }
            try Task.checkCancellation()
            for entry in base.entries {
                guard case .web(let id) = entry.member, let old = try? db.snapshot(id) else { continue }
                if old.url == page.url && old.text.utf8.elementsEqual(page.text.utf8) &&
                    abs(old.captured.timeIntervalSince(page.captured)) < 0.001 { return base }
            }
            try db.insertSnapshot(page)
            var updated = base
            updated.entries.append(.init(id: UUID(), member: .web(page.id)))
            updated.revision += 1
            try db.writeKnowledge(updated, id: updated.id)
            try Task.checkCancellation()
            return updated
        }
    }

    func captureWeb(scope: UUID, pages: [ReaderWebSnapshot], keepCopies: Bool) throws -> [ReaderWebSnapshot] {
        guard (1...32).contains(pages.count) else { throw ReaderKnowledgeError("请检查采集数量。") }
        let db = try knowledgeDatabase(scope)
        return try db.transaction {
            var output = [ReaderWebSnapshot]()
            for page in pages {
                try Task.checkCancellation()
                if !keepCopies {
                    if output.contains(where: { $0.url == page.url && $0.extract == page.extract && $0.text.utf8.elementsEqual(page.text.utf8) }) { continue }
                    let found = try db.matchingSnapshot(page)
                    if let found { output.append(found); continue }
                }
                try db.insertSnapshot(page)
                output.append(page)
            }
            return output
        }
    }

    func registerWebSnapshot(scope: UUID, page: ReaderWebSnapshot) throws {
        let db = try knowledgeDatabase(scope)
        try db.transaction {
            try Task.checkCancellation()
            try db.insertSnapshot(page)
            try Task.checkCancellation()
        }
    }

    func webSnapshot(scope: UUID, id: UUID) throws -> ReaderWebSnapshot {
        try knowledgeDatabase(scope).snapshot(id)
    }

    func reviseWebSnapshot(scope: UUID, base: ReaderKnowledgeBase, entry: ReaderKnowledgeBase.Entry,
                           page: ReaderWebSnapshot) throws -> ReaderKnowledgeBase {
        let db = try knowledgeDatabase(scope)
        return try db.transaction {
            try Task.checkCancellation()
            guard try db.knowledgeBases().contains(base), let index = base.entries.firstIndex(of: entry),
                  case .web(let old) = entry.member, try db.snapshot(old).url == page.url else {
                throw ReaderKnowledgeError("知识库、网页成员或网址已变化，请重新打开。")
            }
            try db.insertSnapshot(page)
            try db.linkSnapshot(page.id, to: old, entry: entry.id)
            var updated = base
            updated.entries[index] = .init(id: entry.id, member: .web(page.id))
            updated.revision += 1
            try db.writeKnowledge(updated, id: updated.id)
            try Task.checkCancellation()
            return updated
        }
    }

    func previousWebSnapshot(scope: UUID, id: UUID) throws -> ReaderWebSnapshot? {
        let db = try knowledgeDatabase(scope)
        guard let parent = try db.snapshotParent(id) else { return nil }
        return try db.snapshot(parent)
    }

    func citedWebSnapshot(scope: UUID, reference: ReaderKnowledgeReference, text: String) throws -> ReaderWebSnapshot {
        guard case .web(let id) = reference.entry.member else { throw ReaderKnowledgeError("引用未指向网页。") }
        try validateKnowledge(scope: scope, selections: [(reference, text)])
        return try webSnapshot(scope: scope, id: id)
    }

    // A frozen citation follows only the uninterrupted history of this membership.
    // Removing and adding the same page again creates a different entry.
    private func retainsReference(_ ref: ReaderKnowledgeReference, in bases: [ReaderKnowledgeBase],
                                  db: ReaderDatabase) throws -> Bool {
        guard let current = bases.first(where: { $0.id == ref.base })?.entries.first(where: { $0.id == ref.entry.id })
        else { return false }
        if current == ref.entry { return true }
        guard case .web(var child) = current.member, case .web(let target) = ref.entry.member else { return false }
        var visited = Set<UUID>()
        while visited.insert(child).inserted, let parent = try db.snapshotParent(child, entry: current.id) {
            try Task.checkCancellation()
            if parent == target { return true }
            child = parent
        }
        return false
    }

    private func snapshotVersion(_ page: ReaderWebSnapshot) -> String {
        let bytes = Data((page.url.absoluteString + "\0" + page.title + "\0" + page.text).utf8)
        return Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    func knowledgeCatalog(scope: UUID) throws -> ([ReaderKnowledgeBase], [ReaderKnowledgeItem]) {
        let db = try knowledgeDatabase(scope)
        let notes = try personalNotes().filter { $0.versions.count == 1 && !$0.current.isPrivate }
        let confirmed = try db.confirmedResults()
        var items = try db.snapshotItems()
        items += notes.map {
            let kind = confirmed.contains($0.current.id) ? "已确认成果" : "笔记"
            return ReaderKnowledgeItem(id: .note($0.id), title: "\(kind) · \($0.displayTitle)")
        }
        for book in try db.read(.book, as: ReaderBook.self) where book.removedAt == nil &&
            !book.requiresPassword && book.pdfEncrypted != true {
            items.append(.init(id: .book(book.id, book.generation.number), title: "书籍 · " + book.title))
        }
        return try (db.knowledgeBases(), items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending })
    }

    @discardableResult
    func saveKnowledge(scope: UUID, previous: ReaderKnowledgeBase?, name: String,
                       members: Set<ReaderKnowledgeBase.Member>) throws -> ReaderKnowledgeBase {
        let db = try knowledgeDatabase(scope)
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.utf8.count <= 240 else { throw ReaderKnowledgeError("请输入有效的知识库名称。") }
        let available = Set(try knowledgeCatalog(scope: scope).1.map(\.id))
        let result: ReaderKnowledgeBase = try db.transaction {
            let bases = try db.knowledgeBases()
            if let previous, !bases.contains(previous) { throw ReaderKnowledgeError("知识库已变化，请刷新。") }
            guard !bases.contains(where: { $0.name == clean && $0.id != previous?.id }) else {
                throw ReaderKnowledgeError("知识库名称已存在。")
            }
            var entries = (previous?.entries ?? []).filter { members.contains($0.member) }
            let additions = members.subtracting(entries.map(\.member))
            guard additions.isSubset(of: available) else { throw ReaderKnowledgeError("资料已不可用。") }
            for member in additions {
                if case .note(let id) = member {
                    guard let note = try personalNotes().first(where: { $0.id == id }) else { throw ReaderNoteError.unavailable }
                    try validateWritingSources(note.current)
                }
                if case .book(let id, let generation) = member {
                    _ = try knowledgeDocument(id, generation: generation)
                }
                entries.append(.init(id: UUID(), member: member))
            }
            let base = ReaderKnowledgeBase(id: previous?.id ?? UUID(), name: clean, entries: entries,
                                           revision: (previous?.revision ?? 0) + 1)
            try db.writeKnowledge(base, id: base.id)
            return base
        }
        NotificationCenter.default.post(name: .readerOrganizationChanged, object: nil)
        return result
    }

    func deleteKnowledge(scope: UUID, base: ReaderKnowledgeBase) throws {
        let db = try knowledgeDatabase(scope)
        try db.transaction {
            guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeError("知识库已变化，请刷新。") }
            try db.writeKnowledge(nil, id: base.id)
            try db.putKnowledgeState("answers." + base.id.uuidString, [ReaderKnowledgeQuestion.Saved]())
            try db.putKnowledgeState("search." + base.id.uuidString, ReaderKnowledgeQuestion.Search(query: "", filter: .init()))
        }
        NotificationCenter.default.post(name: .readerOrganizationChanged, object: nil)
    }

    private struct KnowledgeSource {
        let document: ReaderSearchDocument
        let book: ReaderBook
        let url: URL
        let stamp: VerifiedFile
        let identity: ReaderFileIdentity
        let lease: ReaderReadingLease
        let publication: (any ReaderReflowPublication)?
        let total: Int
        let pageIDs: [String]

        @concurrent
        func passages(_ unit: Int, pdf: ReaderPDFSearchPages?) async throws -> [ReaderSearchPassage] {
            try Task.checkCancellation()
            if let pdf { return try await pdf.passages(on: unit) }
            guard let publication else { throw ReaderFailure.missingBook }
            return try publication.chapter(at: unit).searchPassages().map { ReaderSearchPassage(text: $0) }
        }
    }

    private func knowledgeSource(_ member: ReaderKnowledgeBase.Member) throws -> KnowledgeSource {
        guard case .book(let id, let generation) = member else { throw ReaderFailure.missingBook }
        let lease = try acquireReadingLease(for: .init(bookID: id, number: generation))
        let source = try readableDocument(id, generation: generation)
        try validateFolderEdition(source.book)
        let publication: (any ReaderReflowPublication)?
        let total: Int
        if source.document.format == .pdf {
            publication = nil
            guard let pdf = PDFCatalogSource(url: source.url) else { throw ReaderFailure.missingBook }
            total = pdf.pageCount
        } else {
            let package = try EPUBPackage.openReflow(file: source.url, format: source.document.format)
            publication = package
            total = package.spine.count
        }
        guard total > 0 else { throw ReaderFailure.missingBook }
        return .init(document: source.document, book: source.book, url: source.url,
                     stamp: source.stamp, identity: source.identity, lease: lease, publication: publication, total: total,
                     pageIDs: source.pages ?? (publication == nil ? ReaderPDFAnchor.originalPages(count: total) : []))
    }

    private func knowledgeLabel(_ doc: ReaderSearchDocument, unit: Int, passage: Int) -> String {
        let location = doc.format == .pdf ? "第 \(unit + 1) 页" : "章节 \(unit + 1)"
        return location + " · 段落 \(passage + 1)"
    }

    private struct KnowledgeOCR {
        var passages: [Int: [ReaderAIPDFOCRPassage]] = [:]
        var whole = Set<Int>()
        var unavailable = false

        func revision(_ source: KnowledgeSource, unit: Int, passage: ReaderAIPDFOCRPassage) throws -> String {
            let geometry = try JSONEncoder().encode(passage.regions)
            let bytes = Data((source.pageIDs[unit] + "\0" + passage.text + "\0").utf8) + geometry
            return source.document.key + ":ocr:" + Data(SHA256.hash(data: bytes)).base64EncodedString()
        }

        static func label(_ unit: Int, _ passage: Int) -> String {
            "第 \(unit + 1) 页 · OCR 段落 \(passage + 1)"
        }
    }

    private func knowledgeOCR(_ source: KnowledgeSource) throws -> KnowledgeOCR {
        var result = KnowledgeOCR()
        guard source.document.format == .pdf, source.pageIDs.count == source.total else { return result }
        let snapshot: (pages: [String: [ReaderPDFRecognizedLine]], completed: Set<String>)
        do {
            snapshot = try pdfRecognitionForSummary(source.document.fingerprint, profile: ReaderPDFRecognition.profile(for: []))
        } catch is CancellationError { throw CancellationError() }
        catch {
            // A corrupt recognition cache must not hide a separately verified native text index.
            result.unavailable = true
            return result
        }
        result.passages = try ReaderAIPDFCitation.cachedPassages(snapshot.pages, file: source.url, pageIDs: source.pageIDs)
        result.whole = Set(result.passages.keys.filter { snapshot.completed.contains(source.pageIDs[$0]) })
        return result
    }

    private func bookCoverage(_ source: KnowledgeSource, ocr: KnowledgeOCR, db: ReaderDatabase) throws -> ReaderKnowledgeCoverage {
        var coverage = try db.knowledgeCoverage(source.document, total: source.total,
            running: indexingKnowledge.contains(source.document.key), ocr: Set(ocr.passages.keys), wholeOCR: ocr.whole)
        coverage.ocrUnavailable = ocr.unavailable
        return coverage
    }

    func knowledgeTags(scope: UUID, base: ReaderKnowledgeBase) throws -> [ReaderNoteTag] {
        let db = try knowledgeDatabase(scope)
        guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeError("知识库已变化，请刷新。") }
        let shelf = try personalNoteShelf()
        let members = Set(base.entries.map(\.member))
        let ids = Set(shelf.notes.filter {
            $0.versions.count == 1 && !$0.current.isPrivate && members.contains(.note($0.id))
        }.flatMap(\.tagIDs))
        return shelf.tags.filter { ids.contains($0.id) }
    }

    func knowledgeCoverage(scope: UUID, base: ReaderKnowledgeBase) throws -> [UUID: ReaderKnowledgeCoverage] {
        let db = try knowledgeDatabase(scope)
        guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeError("知识库已变化，请刷新。") }
        let notes = try personalNotes()
        var output = [UUID: ReaderKnowledgeCoverage]()
        for entry in base.entries {
            try Task.checkCancellation()
            do {
                switch entry.member {
                case .web(let id):
                    let page = try db.snapshot(id)
                    output[entry.id] = .init(state: .ready, revision: snapshotVersion(page))
                case .note(let id):
                    guard let note = notes.first(where: { $0.id == id }), note.versions.count == 1,
                          !note.current.isPrivate else { throw ReaderNoteError.unavailable }
                    try validateWritingSources(note.current)
                    output[entry.id] = .init(state: .ready, revision: note.current.id.uuidString)
                case .book:
                    let source = try knowledgeSource(entry.member)
                    output[entry.id] = try bookCoverage(source, ocr: knowledgeOCR(source), db: db)
                }
            } catch is CancellationError { throw CancellationError() }
            catch { output[entry.id] = .init(state: .unavailable) }
        }
        return output
    }

    struct IndexWork: Sendable {
        let entry: ReaderKnowledgeBase.Entry
        let revision: String
    }

    func pendingKnowledge(scope: UUID, base: ReaderKnowledgeBase,
                          coverage: [UUID: ReaderKnowledgeCoverage]) throws -> [IndexWork] {
        let db = try knowledgeDatabase(scope)
        guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeError("请刷新知识库。") }
        return try base.entries.compactMap { entry in
            guard let info = coverage[entry.id], !info.revision.isEmpty, info.state != .unavailable else { return nil }
            switch entry.member {
            case .book: guard info.canIndex else { return nil }
            case .note, .web:
                let key = "indexed." + entry.id.uuidString
                guard try db.knowledgeState(key, as: String.self) != info.revision else { return nil }
            }
            return .init(entry: entry, revision: info.revision)
        }
    }

    func runKnowledgeIndex(scope: UUID, base: ReaderKnowledgeBase, work: [IndexWork],
                           progress: @Sendable (Int, Int) async -> Void = { _, _ in }) async throws -> Int {
        var failures = 0
        for (index, job) in work.enumerated() {
            try Task.checkCancellation()
            await progress(index + 1, work.count)
            let db = try knowledgeDatabase(scope)
            guard try db.knowledgeBases().contains(base), base.entries.contains(job.entry) else {
                throw ReaderKnowledgeError("成员已变化，请重新检查索引队列。")
            }
            do {
                switch job.entry.member {
                case .book:
                    try await indexKnowledge(scope: scope, base: base, entry: job.entry, revision: job.revision)
                    continue
                case .web(let id):
                    let page = try db.snapshot(id)
                    guard snapshotVersion(page) == job.revision else { throw ReaderKnowledgeError("网页已换版") }
                    try db.indexWeb(page, revision: job.revision)
                case .note(let id):
                    guard let note = try personalNotes().first(where: { $0.id == id }), note.versions.count == 1,
                          !note.current.isPrivate, note.current.id.uuidString == job.revision else {
                        throw ReaderKnowledgeError("笔记已换版或不可访问")
                    }
                    try validateWritingSources(note.current)
                    _ = try db.searchPersonalNotes("", revisions: personalNoteShelf().notes.flatMap(\.versions),
                                                   visible: [note.current.id])
                }
                try Task.checkCancellation()
                try db.putKnowledgeState("indexed." + job.entry.id.uuidString, job.revision)
            } catch is CancellationError { throw CancellationError() }
            catch { failures += 1 }
        }
        return failures
    }

    func indexKnowledge(scope: UUID, base: ReaderKnowledgeBase, entry: ReaderKnowledgeBase.Entry,
                        revision: String, discard: Bool = false,
                        progress: @Sendable (Int, Int) async throws -> Void = { _, _ in }) async throws {
        let db = try knowledgeDatabase(scope)
        let stale = ReaderKnowledgeError("来源或成员已变化，或已有任务正在处理。请刷新后重试。")
        guard base.entries.contains(entry), try db.knowledgeBases().contains(base) else { throw stale }
        let source = try knowledgeSource(entry.member)
        let doc = source.document
        guard doc.key == revision, indexingKnowledge.insert(doc.key).inserted else { throw stale }
        defer { indexingKnowledge.remove(doc.key) }
        if discard {
            // Completed units can also belong to the reader or another knowledge base.
            try db.knowledgeCheckpoint(doc, failed: nil)
            return
        }
        try db.knowledgeCheckpoint(doc, failed: false)
        do {
            let pdf = source.publication == nil ? ReaderPDFSearchPages(file: source.url, readingLease: source.lease) : nil
            let done = try indexedSearchUnits(for: doc)
            var count = done.filter { (0..<source.total).contains($0) }.count
            for unit in 0..<source.total where !done.contains(unit) {
                try Task.checkCancellation()
                let passages = try await source.passages(unit, pdf: pdf)
                try Task.checkCancellation()
                try checkTranslationSource(source.book, scope: scope)
                guard try db.knowledgeBases().contains(base),
                      try VerifiedFile(source.url, source.identity) == source.stamp else { throw stale }
                try indexSearchUnit(unit, mappedPassages: passages, in: doc)
                count += 1
                try await progress(count, source.total)
            }
            try Task.checkCancellation()
            try checkTranslationSource(source.book, scope: scope)
            // The reader may have cleared its shared index during an extraction or progress callback.
            let indexed = try indexedSearchUnits(for: doc)
            guard (0..<source.total).allSatisfy(indexed.contains),
                  try db.knowledgeBases().contains(base),
                  try VerifiedFile(source.url, source.identity) == source.stamp else { throw stale }
            try db.knowledgeCheckpoint(doc, failed: nil)
        } catch is CancellationError { throw CancellationError() }
        catch {
            if partitionRevision == scope { try db.knowledgeCheckpoint(doc, failed: true) }
            throw error
        }
    }

    private func knowledgeDocument(_ id: String, generation: Int) throws -> (ReaderSearchDocument, String) {
        do {
            let source = try readableDocument(id, generation: generation)
            try validateFolderEdition(source.book)
            return (source.document, source.book.title)
        } catch is CancellationError { throw CancellationError() }
        catch { throw ReaderKnowledgeError("来源文件或授权已变化，请核验后重新检索。") }
    }

    func translationSource(_ id: String, generation: Int, scope: UUID) throws
        -> (document: ReaderSearchDocument, book: ReaderBook, url: URL, pages: [String]?, lease: ReaderReadingLease) {
        _ = try knowledgeDatabase(scope)
        let lease = try acquireReadingLease(for: .init(bookID: id, number: generation))
        let source = try readableDocument(id, generation: generation)
        return (source.document, source.book, source.url, source.pages, lease)
    }

    func checkTranslationSource(_ original: ReaderBook, scope: UUID) throws {
        let db = try knowledgeDatabase(scope)
        guard let book = try db.read(.book, id: original.id, as: ReaderBook.self),
              book.removedAt == nil, !book.requiresPassword, book.pdfEncrypted != true,
              book.generation == original.generation, try !db.isClosed(book.generation),
              book.pdfRevisionID == original.pdfRevisionID, book.epubRevisionID == original.epubRevisionID
        else { throw ReaderFailure.missingBook }
    }

    private func readableDocument(_ id: String, generation: Int) throws
        -> (document: ReaderSearchDocument, book: ReaderBook, url: URL, pages: [String]?,
            stamp: VerifiedFile, identity: ReaderFileIdentity) {
        let db = try store()
        let missing = ReaderKnowledgeError("书籍不可用、已变化或不允许复制。")
        guard let book = try db.read(.book, id: id, as: ReaderBook.self), book.removedAt == nil,
              book.generation.number == generation, try !db.isClosed(book.generation),
              !book.requiresPassword, book.pdfEncrypted != true else { throw missing }
        var pages: [String]?
        let url: URL
        var format = book.format
        var fingerprint = book.id
        if let revision = book.pdfRevisionID {
            guard let pdf = try pdfRevision(revision, for: id) else { throw missing }
            pages = pdf.pages
            url = try file(for: pdf)
            fingerprint = pdf.file.fingerprint
        } else if let revision = book.epubRevisionID {
            guard let edition = try derivedEPUB(revision, for: book.generation) else { throw missing }
            url = try file(for: edition)
            fingerprint = edition.file.fingerprint
            format = .epub
        } else {
            url = try file(for: book)
        }
        let identity = ReaderFileIdentity(fingerprint: fingerprint, bytes: Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1))
        let stamp = try VerifiedFile(url, identity)
        guard try Self.hashBookFile(url).0 == fingerprint, try VerifiedFile(url, identity) == stamp else { throw missing }
        var doc = ReaderSearchDocument(bookID: id, fingerprint: fingerprint, format: format, generation: generation)
        if format == .pdf {
            guard PDFCatalogSource(url: url)?.permitsUnencryptedCopying == true else { throw missing }
        } else {
            doc.textVersion = EBookChapter.searchTextVersion
            doc.languagePreferences = EBookChapterBuilder.preferredSVGLanguages
        }
        return (doc, book, url, pages, stamp, identity)
    }

    func searchKnowledge(scope: UUID, base: ReaderKnowledgeBase, query: String,
                         filter: ReaderKnowledgeFilter = .init()) throws -> ReaderKnowledgeResults {
        let db = try knowledgeDatabase(scope)
        guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeError("知识库已变化，请刷新。") }
        let normalized = ReaderSearchText.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !normalized.isEmpty else { throw ReaderKnowledgeError("请输入检索词。") }
        let notes = try personalNotes().filter { $0.versions.count == 1 && !$0.current.isPrivate }
        let confirmed = try db.confirmedResults()
        let byID = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0) })
        let entries = base.entries.filter { entry in
            switch entry.member {
            case .book:
                return filter.tag == nil && (filter.kind == nil || filter.kind == .book)
            case .web:
                return !filter.ocrOnly && filter.tag == nil && (filter.kind == nil || filter.kind == .web)
            case .note(let id):
                guard !filter.ocrOnly else { return false }
                guard let note = byID[id] else { return filter.kind == nil && filter.tag == nil }
                if let tag = filter.tag, !note.tagIDs.contains(tag) { return false }
                let kind: ReaderKnowledgeFilter.Kind = confirmed.contains(note.current.id) ? .result : .note
                return filter.kind == nil || filter.kind == kind
            }
        }
        let members = Set(entries.map(\.member))
        let visible = Set(notes.filter { members.contains(.note($0.id)) }.map { $0.current.id })
        let hits = visible.isEmpty || !filter.accepts(.ready) ? [] : try searchPersonalNotes(normalized, visibleRevisions: visible)
        var result = ReaderKnowledgeResults()
        for entry in entries {
            try Task.checkCancellation()
            func checkName(_ title: String) {
                if !filter.ocrOnly && ReaderSearchText.normalize(title).contains(normalized) {
                    result.names.append(.init(id: entry.member, title: title))
                }
            }
            func add(_ source: String, _ title: String, _ revision: String, _ unit: Int, _ passage: Int,
                     _ anchor: String, _ match: NSRange) {
                guard let range = Range(match, in: source) else { return }
                let first = source.index(range.lowerBound, offsetBy: -450, limitedBy: source.startIndex) ?? source.startIndex
                let end = source.index(range.upperBound, offsetBy: 450, limitedBy: source.endIndex) ?? source.endIndex
                let excerpt = String(source[first..<end])
                guard !excerpt.isEmpty, excerpt.utf8.count <= 24000 else { return }
                let ref = ReaderKnowledgeReference(base: base.id, entry: entry, revision: revision,
                    unit: unit, passage: passage, start: source[..<first].utf8.count, label: anchor)
                let location: String
                if case .web = entry.member {
                    // Keep full URLs in the citation, outside the model's bounded source title.
                    location = "网页快照"
                    if result.hits.last?.reference == ref { return }
                } else {
                    location = anchor
                }
                result.hits.append(.init(reference: ref, title: String(title.prefix(80)) + " · " + location, text: excerpt,
                                         matchRange: match, normalizedQuery: normalized))
            }
            switch entry.member {
            case .web(let id):
                guard let page = try? db.snapshot(id) else {
                    if filter.accepts(.unavailable) { result.coverage.append("网页快照不可用") }
                    continue
                }
                guard filter.accepts(.ready) else { continue }
                checkName(page.title)
                let version = snapshotVersion(page)
                result.coverage.append("\(page.title) · 已检索静态正文")
                for hit in try db.webHits(page, revision: version, query: normalized) {
                    add(page.text, page.title, version, 0, 0, page.url.absoluteString, hit.range)
                }
            case .note(let id):
                guard let note = notes.first(where: { $0.id == id }) else {
                    if filter.accepts(.unavailable) { result.coverage.append("笔记已不可用或有冲突版本") }
                    continue
                }
                let version = note.current
                do { try validateWritingSources(version) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    if filter.accepts(.unavailable) { result.coverage.append("笔记出处已不可访问，已跳过") }
                    continue
                }
                guard filter.accepts(.ready) else { continue }
                checkName(note.displayTitle)
                result.coverage.append("\(note.displayTitle) · 正文已检索")
                let firstHit = result.hits.count
                for hit in hits where hit.noteID == id {
                    if result.hits.count - firstHit >= 12 { break }
                    guard let bytes = hit.sourceBytes(in: version),
                          let index = version.blocks.firstIndex(where: { $0.start <= bytes.lowerBound && $0.end > bytes.lowerBound }),
                          let text = String(data: version.source.subdata(in: bytes), encoding: .utf8),
                          let match = ReaderSearchText.hits(in: text, normalizedQuery: normalized, unit: 0, passage: 0, limit: 1).first else { continue }
                    add(text, note.displayTitle, version.id.uuidString, bytes.lowerBound, bytes.upperBound,
                        "段落 \(index + 1)", match.range)
                }
            case .book(let id, let generation):
                do {
                    let source = try knowledgeSource(.book(id, generation))
                    let doc = source.document, title = source.book.title
                    if filter.ocrOnly && doc.format != .pdf { continue }
                    let ocr = try knowledgeOCR(source)
                    let coverage = try bookCoverage(source, ocr: ocr, db: db)
                    guard filter.accepts(coverage.state) else { continue }
                    checkName(title)
                    let gap = filter.ocrOnly && !ocr.unavailable && ocr.passages.isEmpty ? " · 无 OCR 文字" : ""
                    result.coverage.append("\(title) · \(coverage.summary)\(gap)")
                    guard coverage.searchable > 0 else { continue }
                    let firstHit = result.hits.count
                    let native = filter.ocrOnly ? [] : try searchIndexedText(normalized, in: doc, unit: nil, limit: 12, firstInPassage: true)
                    for hit in native where (0..<source.total).contains(hit.unit) {
                        guard let text = try db.knowledgePassage(in: doc, unit: hit.unit, passage: hit.passage) else { continue }
                        add(text, title, doc.key, hit.unit, hit.passage,
                            knowledgeLabel(doc, unit: hit.unit, passage: hit.passage), hit.range)
                    }
                    for unit in ocr.passages.keys.sorted() {
                        try Task.checkCancellation()
                        if result.hits.count - firstHit >= 12 { break }
                        for (index, passage) in (ocr.passages[unit] ?? []).enumerated() {
                            if result.hits.count - firstHit >= 12 { break }
                            guard let hit = ReaderSearchText.hits(in: passage.text, normalizedQuery: normalized,
                                unit: unit, passage: index, limit: 1).first else { continue }
                            let revision = try ocr.revision(source, unit: unit, passage: passage)
                            add(passage.text, title, revision, unit, index, KnowledgeOCR.label(unit, index), hit.range)
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if filter.accepts(.unavailable) {
                        result.coverage.append("书籍不可访问 · 请检查文件、版本与复制授权。")
                    }
                }
            }
        }
        return result
    }

    func validateKnowledge(scope: UUID, selections: [(ReaderKnowledgeReference, String)]) throws {
        _ = try resolveKnowledge(scope: scope, selections: selections, opening: nil)
    }

    // Research may keep a frozen note revision while its original membership
    // and the current public note remain accessible. Other callers require latest.
    func validateResearchSources(scope: UUID, selections: [(ReaderKnowledgeReference, String)]) throws -> Bool {
        var newer = false
        _ = try resolveKnowledge(scope: scope, selections: selections, opening: nil, historical: { newer = true })
        return newer
    }

    // Archives contain no linked quote text. Re-read the frozen passage
    // under the receiving account before revealing even a single excerpt.
    func archivedQuote(scope: UUID, reference: ReaderKnowledgeReference,
                       offset: Int, length: Int, digest: String) throws -> String {
        let invalid = ReaderKnowledgeError("此设备未获授权，或无法核对原修订。")
        guard (0..<24000).contains(offset), (1...24000).contains(length),
              reference.start >= 0, reference.start <= Int.max - offset else { throw invalid }
        var result: String?
        _ = try resolveKnowledge(scope: scope, selections: [(reference, "")], opening: nil,
            historical: {}, archive: { data in
                let start = reference.start + offset
                guard start <= data.count, length <= data.count - start else { throw invalid }
                let bytes = data.subdata(in: start..<(start + length))
                guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else { throw invalid }
                result = String(data: bytes, encoding: .utf8)
            })
        guard let result else { throw invalid }
        return result
    }

    enum KnowledgeLocation: Sendable {
        case note(ReaderCitedNote)
        case web(ReaderWebSnapshot, NSRange)
        case book(ReaderPreparedBookCitation, ReaderSourceCitation)
    }

    func knowledgeLocation(scope: UUID, hit: ReaderKnowledgeHit, allowHistorical: Bool = false) throws -> KnowledgeLocation {
        guard let location = try resolveKnowledge(scope: scope, selections: [(hit.reference, hit.text)], opening: hit,
                                                  historical: allowHistorical ? {} : nil)
        else { throw ReaderAINoteCitationError.passageUnavailable }
        return location
    }

    private func resolveKnowledge(scope: UUID, selections: [(ReaderKnowledgeReference, String)],
                                  opening: ReaderKnowledgeHit?, historical: (() -> Void)? = nil,
                                  archive: ((Data) throws -> Void)? = nil) throws -> KnowledgeLocation? {
        let db = try knowledgeDatabase(scope)
        guard !selections.isEmpty else { return nil }
        let bases = try db.knowledgeBases()
        let invalid = ReaderKnowledgeError("来源修订、授权或知识库成员已变化。请移除失效来源并重新检索。")
        var documents: [ReaderKnowledgeBase.Member: KnowledgeSource] = [:]
        var recognition: [ReaderKnowledgeBase.Member: KnowledgeOCR] = [:]
        for (ref, text) in selections {
            guard try retainsReference(ref, in: bases, db: db) else {
                throw ReaderKnowledgeError("知识库成员或原授权已撤销，请重新选取资料。")
            }
            guard archive != nil || !text.isEmpty, ref.start >= 0 else { throw invalid }
            let body: Data
            var snapshot: ReaderWebSnapshot?
            var revision: ReaderNoteRevision?
            switch ref.entry.member {
            case .web(let id):
                guard let page = try? db.snapshot(id), ref.revision == snapshotVersion(page),
                      ref.unit == 0, ref.passage == 0, ref.label == page.url.absoluteString else { throw invalid }
                snapshot = page
                body = Data(page.text.utf8)
            case .note(let id):
                guard let note = try personalNotes().first(where: { $0.id == id }), note.versions.count == 1,
                      !note.current.isPrivate else { throw invalid }
                let frozen: ReaderNoteRevision
                if note.current.id.uuidString == ref.revision {
                    frozen = note.current
                } else {
                    guard let historical,
                          let saved = try db.read(.noteRevision, id: ref.revision, as: ReaderNoteRevision.self),
                          saved.noteID == id, saved.id.uuidString == ref.revision, !saved.isPrivate,
                          (try? saved.validate()) != nil else { throw invalid }
                    frozen = saved
                    historical()
                }
                guard ref.unit >= 0, ref.unit < ref.passage, ref.passage <= frozen.source.count,
                      let block = frozen.blocks.firstIndex(where: { $0.start <= ref.unit && $0.end > ref.unit }),
                      ref.label == "段落 \(block + 1)" else { throw invalid }
                do { try validateWritingSources(frozen) }
                catch is CancellationError { throw CancellationError() }
                catch { throw invalid }
                revision = frozen
                body = frozen.source.subdata(in: ref.unit..<ref.passage)
            case .book:
                let member = ref.entry.member
                if documents[member] == nil {
                    do { documents[member] = try knowledgeSource(member) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw invalid }
                }
                guard let source = documents[member], (0..<source.total).contains(ref.unit), ref.passage >= 0 else { throw invalid }
                if ref.revision == source.document.key {
                    guard ref.passage < Int.max, ref.label == knowledgeLabel(source.document, unit: ref.unit, passage: ref.passage),
                          let passage = try db.knowledgePassage(in: source.document, unit: ref.unit, passage: ref.passage)
                    else { throw invalid }
                    body = Data(passage.utf8)
                } else {
                    if recognition[member] == nil { recognition[member] = try knowledgeOCR(source) }
                    guard let ocr = recognition[member], let passages = ocr.passages[ref.unit],
                          passages.indices.contains(ref.passage), ref.label == KnowledgeOCR.label(ref.unit, ref.passage),
                          try ocr.revision(source, unit: ref.unit, passage: passages[ref.passage]) == ref.revision else { throw invalid }
                    body = Data(passages[ref.passage].text.utf8)
                }
            }
            if let archive { try archive(body); continue }
            guard body.dropFirst(ref.start).starts(with: text.utf8) else { throw invalid }
            guard let hit = opening else { continue }
            try Task.checkCancellation()
            guard let match = hit.matchRange, match.location >= 0, match.length > 0,
                  let passage = String(data: body, encoding: .utf8),
                  match.location <= passage.utf16.count, match.length <= passage.utf16.count - match.location,
                  let range = Range(match, in: passage) else { throw invalid }
            let lower = passage[..<range.lowerBound].utf8.count
            let upper = lower + passage[range].utf8.count
            guard lower >= ref.start, upper <= ref.start + text.utf8.count else { throw invalid }
            if let snapshot { return .web(snapshot, match) }
            if let revision {
                let note = ReaderCitedNote(revision: revision, sourceBytes: (ref.unit + lower)..<(ref.unit + upper))
                guard note.sourceRange != nil else { throw invalid }
                return .note(note)
            }
            guard let source = documents[ref.entry.member] else { throw invalid }
            let target = try knowledgeBookTarget(hit, source: source, match: match, text: String(passage[range]),
                                                 ocr: recognition[ref.entry.member])
            let book = source.book
            let version = book.format == .pdf ? book.pdfRevisionID : book.epubRevisionID
            let citation = ReaderSourceCitation(source: .book(book.generation, revision: version?.lowercased()), target: target)
            let edition = try citedBookEdition(for: citation)
            guard edition.isCurrent, edition.file == source.identity,
                  try VerifiedFile(source.url, source.identity) == source.stamp else { throw invalid }
            return .book(.init(edition: edition, file: source.url, lease: source.lease), citation)
        }
        return nil
    }

    private func knowledgeBookTarget(_ hit: ReaderKnowledgeHit, source: KnowledgeSource, match: NSRange,
                                     text: String, ocr: KnowledgeOCR?) throws -> ReaderAICitationTarget {
        let ref = hit.reference
        let fingerprint = source.document.fingerprint
        let missing = ReaderAINoteCitationError.passageUnavailable
        if let publication = source.publication {
            let chapter = try publication.chapter(at: ref.unit)
            let search = ReaderSearchHit(unit: ref.unit, passage: ref.passage, range: match, match: text, excerpt: hit.text)
            let range: Range<Int>
            switch chapter.searchTarget(for: search) {
            case .body(let body): range = body
            case .ruby(let reading): range = reading.base
            case nil: throw missing
            }
            guard let location = EBookAnchor.location(in: chapter, range: range, revision: fingerprint,
                spineID: publication.spine[ref.unit].resource.id, sectionCount: publication.spine.count) else { throw missing }
            let target = ReaderAICitationTarget(label: ref.label, anchor: .reflow(location),
                text: (chapter.text.string as NSString).substring(with: NSRange(range)))
            guard target.reflowRange(in: chapter, revision: fingerprint) == range else { throw missing }
            return target
        }
        // OCR revisions were verified against freshly checked page geometry and permissions above.
        if ref.revision != source.document.key {
            guard let passages = ocr?.passages[ref.unit], passages.indices.contains(ref.passage) else { throw missing }
            let passage = passages[ref.passage]
            return .init(label: ref.label, anchor: .pdfOCR(fingerprint: fingerprint, pageID: source.pageIDs[ref.unit],
                                                          regions: passage.regions), text: passage.text)
        }
        let pdf = try ReaderCitedPDFSource(file: source.url, fingerprint: fingerprint, pages: source.pageIDs)
        guard !pdf.reader.isEncrypted, pdf.reader.allowsCopying else { throw missing }
        let page = try pdf.reader.text(ref.unit + 1)
        let passages = try ReaderPDFNativeSearch.passages(on: page, geometry: pdf.reader.geometry(ref.unit + 1))
        guard passages.indices.contains(ref.passage), !hit.normalizedQuery.isEmpty else { throw missing }
        let passage = passages[ref.passage]
        guard let original = ReaderSearchText.hits(in: passage.text, normalizedQuery: hit.normalizedQuery,
                  unit: ref.unit, passage: ref.passage, limit: 1, removingLayout: passage.layoutRemovals,
                  pdfGeometry: passage.pdfGeometry).first,
              original.range == match, original.match.utf8.elementsEqual(text.utf8),
              let target = try pdf.indexedPassage(original, context: false)?.citation else { throw missing }
        return target
    }
}

extension ReaderLibrary {
    func knowledgeExportPreview(scope: UUID, base: ReaderKnowledgeBase) throws -> ReaderKnowledgeExport {
        try knowledgeExport(scope: scope, base: base, writingTo: nil)
    }

    func publishKnowledge(scope: UUID, base: ReaderKnowledgeBase, preview: ReaderKnowledgeExport,
                          parent: URL) throws -> URL {
        guard try knowledgeExportPreview(scope: scope, base: base) == preview else { throw ReaderKnowledgeExport.changed }
        return try ReaderKnowledgeExport.publish(in: parent) { stage in
            // Only regenerated paths reach the filesystem, never paths from the caller's preview.
            let written = try knowledgeExport(scope: scope, base: base, writingTo: stage)
            guard written == preview else { throw ReaderKnowledgeExport.changed }
            try written.json().write(to: stage.appending(path: "manifest.json"), options: .withoutOverwriting)
            guard try knowledgeExportPreview(scope: scope, base: base) == written else { throw ReaderKnowledgeExport.changed }
        }
    }

    private func knowledgeExport(scope: UUID, base: ReaderKnowledgeBase, writingTo stage: URL?) throws -> ReaderKnowledgeExport {
        let db = try knowledgeDatabase(scope)
        guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeExport.changed }
        let notes = try personalNotes().filter { $0.versions.count == 1 && !$0.current.isPrivate }
        let byID = Dictionary(uniqueKeysWithValues: notes.map { ($0.id, $0.current) })
        let confirmed = try db.confirmedResults()
        var entries: [ReaderKnowledgeExport.Entry] = []

        func document(_ path: String, bytes: Data) throws -> ReaderKnowledgeExport.File {
            if let stage {
                let target = stage.appending(path: path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: target, options: .withoutOverwriting)
            }
            return .init(path: path, bytes: Int64(bytes.count), sha256: ReaderKnowledgeExport.digest(bytes))
        }

        for entry in base.entries {
            try Task.checkCancellation()
            var item = ReaderKnowledgeExport.Entry(id: entry.id)
            defer { entries.append(item) }
            switch entry.member {
            case .book(let id, let generation):
                do {
                    let source = try readableDocument(id, generation: generation)
                    try validateFolderEdition(source.book)
                    item.kind = "书籍"
                    item.title = source.book.title
                    item.author = source.book.author
                    item.format = source.document.format.rawValue
                    item.sourceID = id
                    item.generation = generation
                    item.revision = source.document.fingerprint
                } catch is CancellationError { throw CancellationError() }
                catch { item.omissions.append("书籍缺失、版本变化或复制受限") }
            case .web(let id):
                guard let page = try? db.snapshot(id) else {
                    item.omissions.append("网页快照不可用")
                    continue
                }
                item.kind = "网页快照"
                item.title = page.title
                item.address = page.url.absoluteString
                item.captured = page.captured
                item.fetched = page.fetched
                item.sourceID = id.uuidString
                item.revision = snapshotVersion(page)
                item.files = [try document("web/\(id.uuidString).txt", bytes: Data(page.text.utf8))]
            case .note(let id):
                guard let note = byID[id] else {
                    item.omissions.append("笔记不可用、私密或有冲突版本")
                    continue
                }
                do { try validatePublicNote(note) }
                catch is CancellationError { throw CancellationError() }
                catch {
                    item.omissions.append("笔记出处未通过核验")
                    continue
                }
                item.kind = confirmed.contains(note.id) ? "已确认成果" : "笔记"
                item.title = note.title
                item.sourceID = id.uuidString
                item.revision = note.id.uuidString
                let directory = "notes/\(id.uuidString)"
                item.files = [try document(directory + "/Note.md", bytes: note.source)]
                var seen = Set<UUID>()
                var missing = Set<String>()
                for ref in ReaderNoteAttachmentReference.read(note.markdown) {
                    try Task.checkCancellation()
                    let attachment: ReaderNoteAttachment
                    let url: URL
                    do {
                        guard let record = try noteAttachment(ref.id), record.isValid, ref.matches(record),
                              let owner = byID[record.noteID] else { throw ReaderNoteError.unavailable }
                        // A stale link with the same UUID must not suppress a later valid filename.
                        if seen.contains(record.id) { continue }
                        if record.noteID != id { try validatePublicNote(owner) }
                        attachment = record
                        url = try file(for: record)
                        try Self.checkKnowledgeAttachment(url)
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        if missing.insert(ref.id.uuidString + "/" + ref.filename).inserted {
                            item.omissions.append("附件 \(ref.filename) 缺失、受限或未通过核验")
                        }
                        continue
                    }
                    seen.insert(attachment.id)
                    let path = "\(directory)/attachments/\(attachment.id.uuidString)/\(attachment.filename)"
                    if let stage {
                        let target = stage.appending(path: path)
                        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let (hash, count) = try Self.copyAndHash(source: url, destination: target)
                        guard hash == attachment.file.fingerprint, count == attachment.file.bytes else {
                            throw ReaderKnowledgeExport.changed
                        }
                    }
                    item.files.append(.init(path: path, bytes: attachment.file.bytes, sha256: attachment.file.fingerprint))
                }
            }
        }
        try Task.checkCancellation()
        guard try db.knowledgeBases().contains(base) else { throw ReaderKnowledgeExport.changed }
        return .init(schema: 1, id: base.id, name: base.name, revision: base.revision, entries: entries)
    }

    private static func checkKnowledgeAttachment(_ url: URL) throws {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ReaderNoteAttachmentError.invalidFile }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 1024) ?? Data()
        if url.pathExtension.lowercased() == "pdf" || header.range(of: Data("%PDF-".utf8)) != nil {
            guard PDFCatalogSource(url: url)?.permitsUnencryptedCopying == true else {
                throw ReaderNoteAttachmentError.invalidFile
            }
        }
    }
}

extension ReaderLibrary {
    struct KnowledgeCollectionPreview: Equatable, Sendable {
        struct Row: Identifiable, Equatable, Sendable {
            enum Status: String, Sendable {
                case add = "将加入"
                case existing = "已有成员"
                case restricted = "跳过 · 加密或需要密码"
                case missing = "跳过 · 书籍已移除或尚未同步"
                case changed = "跳过 · 书籍代次已变化"
                case unavailable = "跳过 · 文件不可用、已变化或复制受限"
            }

            let membership: ReaderCollectionEntry
            let title: String
            let status: Status
            var revision: String?
            var id: String { membership.id }
            var member: ReaderKnowledgeBase.Member {
                .book(membership.bookID, membership.libraryGeneration ?? 0)
            }
        }

        let scope: UUID
        let base: ReaderKnowledgeBase
        let collection: ReaderCollection
        let rows: [Row]
        var additions: [Row] { rows.filter { $0.status == .add } }
        var existing: Int { rows.filter { $0.status == .existing }.count }
        var skipped: Int { rows.count - additions.count - existing }
    }

    func knowledgeCollections(scope: UUID) throws -> [ReaderCollection] {
        try knowledgeDatabase(scope).read(.collection, as: ReaderCollection.self).sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private func knowledgeMemberships(_ db: ReaderDatabase, collection: ReaderCollection,
                                      base: ReaderKnowledgeBase) throws -> [ReaderCollectionEntry] {
        guard try db.knowledgeBases().contains(base),
              try db.read(.collection, id: collection.id, as: ReaderCollection.self) == collection else {
            throw ReaderKnowledgeError("收藏或知识库已变化，请刷新后重新选择。")
        }
        return try db.read(.membership, as: ReaderCollectionEntry.self)
            .filter { $0.collectionID == collection.id }
            .sorted(by: ReaderCollectionEntry.comesBefore)
    }

    private struct VerifiedCollectionBook {
        let book: ReaderBook
        let url: URL
        let identity: ReaderFileIdentity
        let stamp: VerifiedFile
        let lease: ReaderReadingLease
    }

    private func prepareKnowledgeCollection(scope: UUID, collection: ReaderCollection, base: ReaderKnowledgeBase)
        throws -> (preview: KnowledgeCollectionPreview, verified: [VerifiedCollectionBook]) {
        let db = try knowledgeDatabase(scope)
        let memberships = try knowledgeMemberships(db, collection: collection, base: base)
        let members = Set(base.entries.map(\.member))
        var verified = [VerifiedCollectionBook]()
        let rows = try memberships.map { entry -> KnowledgeCollectionPreview.Row in
            try Task.checkCancellation()
            let generation = entry.libraryGeneration ?? 0
            guard let book = try db.read(.book, id: entry.bookID, as: ReaderBook.self), book.removedAt == nil else {
                return .init(membership: entry, title: "书目 " + entry.bookID.prefix(12), status: .missing)
            }
            guard book.generation.number == generation else {
                return .init(membership: entry, title: book.title, status: .changed)
            }
            if members.contains(.book(book.id, generation)) {
                return .init(membership: entry, title: book.title, status: .existing)
            }
            guard !book.requiresPassword, book.pdfEncrypted != true else {
                return .init(membership: entry, title: book.title, status: .restricted)
            }
            do {
                let lease = try acquireReadingLease(for: book.generation)
                let source = try readableDocument(book.id, generation: generation)
                try validateFolderEdition(source.book)
                verified.append(.init(book: source.book, url: source.url, identity: source.identity,
                                      stamp: source.stamp, lease: lease))
                return .init(membership: entry, title: source.book.title, status: .add, revision: source.document.key)
            } catch is CancellationError { throw CancellationError() }
            catch { return .init(membership: entry, title: book.title, status: .unavailable) }
        }
        try Task.checkCancellation()
        return (.init(scope: scope, base: base, collection: collection, rows: rows), verified)
    }

    func previewKnowledgeCollection(scope: UUID, collection: ReaderCollection, base: ReaderKnowledgeBase)
        throws -> KnowledgeCollectionPreview {
        try prepareKnowledgeCollection(scope: scope, collection: collection, base: base).preview
    }

    func addKnowledgeCollection(scope: UUID, preview: KnowledgeCollectionPreview) throws -> ReaderKnowledgeBase {
        guard scope == preview.scope else { throw ReaderFailure.cloudAccountChanged }
        let db = try knowledgeDatabase(scope)
        let stale = ReaderKnowledgeError("收藏顺序、书籍版本或访问权限已变化，请重新预览。")
        // Verify content outside the SQLite write lock, then recheck metadata and file identities at commit.
        let current = try prepareKnowledgeCollection(scope: scope, collection: preview.collection, base: preview.base)
        guard current.preview == preview else { throw stale }
        let additions = current.preview.additions
        guard !additions.isEmpty else { return preview.base }
        return try db.transaction {
            let rows = try knowledgeMemberships(db, collection: preview.collection, base: preview.base)
            guard rows == preview.rows.map(\.membership) else { throw stale }
            for source in current.verified {
                try Task.checkCancellation()
                try checkTranslationSource(source.book, scope: scope)
                guard try VerifiedFile(source.url, source.identity) == source.stamp else { throw stale }
            }
            var updated = preview.base
            updated.entries += additions.map { .init(id: UUID(), member: $0.member) }
            updated.revision += 1
            try db.writeKnowledge(updated, id: updated.id)
            try Task.checkCancellation()
            return updated
        }
    }
}

extension ReaderLibrary {
    func homePDFHistory(_ fingerprints: Set<String>) throws -> [ReaderHomeIndex.PDFOffer] {
        let db = try store()
        let books = try db.read(.book, as: ReaderBook.self).filter {
            fingerprints.contains($0.id) && $0.format == .pdf && $0.removedAt == nil &&
                !$0.requiresPassword && $0.pdfEncrypted != true
        }
        let eligible = Dictionary(uniqueKeysWithValues: books.map { ($0.generation, $0) })
        guard !eligible.isEmpty else { return [] }
        return try db.read(.pdfRevision, as: ReaderPDFRevision.self).compactMap { revision in
            let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
            guard let book = eligible[scope] else { return nil }
            var copy = revision
            copy.restoredCitationSources = nil
            return ReaderHomeIndex.PDFOffer(revision: copy, selected: book.pdfRevisionID == copy.id)
        }.sorted { !$0.selected && $1.selected }
    }

    func needsHomeRevision(_ revision: ReaderPDFRevision, root: URL) throws -> Bool {
        let db = try store()
        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
        try ReaderCloudMerge.decode(.init(kind: .pdfRevision, id: revision.id, version: "local",
                                          payload: try JSONEncoder().encode(revision)))
        guard try !db.isLocalBook(scope.bookID), let book = try db.read(.book, id: scope.bookID, as: ReaderBook.self),
              book.generation == scope, book.format == .pdf, book.removedAt == nil,
              !book.requiresPassword, book.pdfEncrypted != true, try !db.isClosed(scope),
              let home = try linkedBookFolder(ReaderBookFolder.home),
              home.access.url.resolvingSymlinksInPath() == root.resolvingSymlinksInPath() else { return false }
        guard let existing = try db.read(.pdfRevision, id: revision.id, as: ReaderPDFRevision.self) else {
            return try !db.hasRecordHistory(.pdfRevision, id: revision.id)
        }
        guard existing.bookID == scope.bookID, (existing.libraryGeneration ?? 0) == scope.number,
              existing.parentID == revision.parentID, existing.file == revision.file,
              existing.pages == revision.pages, existing.embeddedAnnotations == revision.embeddedAnnotations
        else { return false }
        // The periodic scan should not hash every historical PDF again.
        do {
            let ref = try revisionReference(existing.id, scope: scope)
            let url: URL
            if let ref {
                guard let folder = try linkedBookFolder(ref.location) else { return true }
                url = try folder.file(ref.path)
            } else {
                url = try revisionFile(for: existing.file)
            }
            let stamp = try VerifiedFile(url, existing.file)
            if isVerified(url, stamp) { return false }
            try Self.verifyBookFile(url, existing.file)
            guard try VerifiedFile(url, existing.file) == stamp else { return true }
            rememberVerification(url, stamp)
            return false
        } catch is CancellationError { throw CancellationError() }
        catch { return true }
    }

    func installHomeRevision(_ source: URL, offer: ReaderHomeIndex.PDFOffer, root: URL) throws -> Bool {
        var revision = offer.revision
        guard try needsHomeRevision(revision, root: root) else { return false }
        let db = try store()
        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
        let existing = try pdfRevision(revision.id, for: revision.bookID)
        try Self.validateRevisionPDF(source, revision: revision)
        let file = revision.file
        let path = try publishInbox(source, in: root, useInbox: false, revisions: true,
                                    name: file.fingerprint + ".pdf", format: .pdf,
                                    fingerprint: file.fingerprint, size: file.bytes, operation: UUID()) { _ in }
        try Task.checkCancellation()
        try db.transaction {
            try db.locateRevision(revision.id, scope: scope, reference: .init(ReaderBookFolder.home, path))
            // Repair a missing file without replacing existing local metadata.
            guard existing == nil else { return }
            revision.folderBacked = true
            revision.restoredCitationSources = nil
            try db.save(revision, kind: .pdfRevision, id: revision.id)
            guard offer.selected, var book = try db.read(.book, id: scope.bookID, as: ReaderBook.self) else { return }
            // Never replace an independent local branch or roll back to an ancestor.
            if let local = book.pdfRevisionID {
                var parent = revision.parentID
                var seen = Set<String>()
                while let id = parent, id != local, seen.insert(id).inserted {
                    parent = try pdfRevision(id, for: book.id)?.parentID
                }
                guard parent == local else { return }
            }
            book.pdfRevisionID = revision.id
            try db.save(book, kind: .book, id: book.id)
        }
        return true
    }

    // Never export notes, chat, collection membership or provider grants.
    func homeReadingRecords(_ fingerprints: Set<String>, includeHistory: Bool = false) throws -> [ReaderBackupRecord] {
        let db = try store()
        let rows = try db.backupRecords(readingOnly: true)
        var allowed = Set<ReaderBookGeneration>()
        var records = [ReaderBackupRecord]()
        for row in rows where row.kind == .book && fingerprints.contains(row.id) {
            var book = try JSONDecoder().decode(ReaderBook.self, from: row.payload)
            guard try !db.isLocalBook(book.id), book.removedAt == nil, includeHistory || book.pdfRevisionID == nil, book.epubRevisionID == nil,
                  !book.requiresPassword, book.pdfEncrypted != true else { continue }
            allowed.insert(book.generation)
            book.coverPreview = nil
            book.restoredCitationSources = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            records.append(.init(kind: .book, id: book.id, payload: try encoder.encode(book)))
        }
        for row in rows where row.kind != .book {
            if let scope = try row.scope(), allowed.contains(scope) { records.append(row) }
        }
        return records
    }

    func mergeHomeReading(_ records: [ReaderBackupRecord], fingerprints: Set<String>) throws -> Bool {
        let db = try store()
        var changed = false
        try db.transaction {
            for record in records {
                try Task.checkCancellation()
                guard [.book, .bookmark, .pdfMark, .textMark].contains(record.kind),
                      let scope = try record.scope(), fingerprints.contains(scope.bookID),
                      try !db.isLocalBook(scope.bookID),
                      let book = try db.read(.book, id: scope.bookID, as: ReaderBook.self),
                      book.generation == scope, book.removedAt == nil, !book.requiresPassword, book.pdfEncrypted != true,
                      book.epubRevisionID == nil else { continue }
                let current = try db.currentPayload(of: record)
                if record.kind != .book, try db.hasRecordHistory(record.kind, id: record.id) { continue }
                try ReaderCloudMerge.decode(.init(kind: record.kind, id: record.id, version: "local", payload: record.payload))
                var payload = record.payload
                if record.kind == .book {
                    let other = try JSONDecoder().decode(ReaderBook.self, from: payload)
                    guard let current, other.id == book.id, other.format == book.format, other.bytes == book.bytes,
                          other.pdfRevisionID == book.pdfRevisionID, other.epubRevisionID == nil else { continue }
                    payload = try ReaderCloudMerge.mergingDirectReading(payload, into: current)
                }
                guard !ReaderCloudMerge.equivalent(current, payload) else { continue }
                try db.savePayload(payload, kind: record.kind, id: record.id)
                changed = true
            }
        }
        return changed
    }
}

// Only the small preview travels with ReaderBook. The local tiers are disposable,
// keyed by the source revision, and never participate in opening a publication.
final class ReaderCoverCache: Sendable {
    static let shared = ReaderCoverCache(directory: URL.cachesDirectory.appending(path: "ReaderCovers-v1"))
    private let directory: URL
    private let memory = Mutex(NSCache<NSString, CGImage>())
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let writes = Mutex(0)

    init(directory: URL) {
        self.directory = directory
        memory.withLock { $0.totalCostLimit = 32 * 1024 * 1024 }
    }

    @concurrent
    func image(_ source: ReaderImportSource, format: ReaderFormat, tier: ReaderCoverTier,
               bytes: Int64? = nil, cachedOnly: Bool = false) async throws -> CGImage? {
        try Task.checkCancellation()
        let file = source.url
        guard tier != .preview, !ReaderBookFolder.placeholder(file) else { return nil }
        let stamp = try ReaderLibrary.FileStamp(file)
        guard bytes == nil || stamp.identity.bytes == bytes else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let identity = try encoder.encode(stamp.identity).base64EncodedString()
        let key = "\(file.path)|\(format.rawValue)|\(stamp.changed).\(stamp.nanos)|\(identity)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = "\(digest)-\(tier.rawValue).jpg"
        let url = directory.appending(path: name)
        if let image = memory.withLock({ $0.object(forKey: name as NSString) }) { return image }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= tier.byteLimit,
           let data = try? Data(contentsOf: url), let image = decode(data, tier: tier) {
            remember(image, name)
            return image
        }
        guard !cachedOnly else { return nil }
        // Serialize expensive cold misses separately from book opening and import.
        return try await source.coordinatedRead(queue: queue) { [self] local, check in
            try check()
            guard try ReaderLibrary.FileStamp(local) == stamp else { return nil }
            if let image = memory.withLock({ $0.object(forKey: name as NSString) }) { return image }
            let data: Data?
            switch format {
            case .epub:
                data = EPUBImport.readCoverPreview(in: try EPUBPackage(file: local), tier: tier)
            case .pdf:
                data = PDFCatalogSource(url: local)?.cover.flatMap { ReaderLibrary.pdfCover($0, tier: tier) }
            case .azw3, .mobi:
                data = try KindleFile(file: local).source.coverPreview { ReaderPublicationMetadata.makeCoverPreview($0, tier: tier) }
            }
            try check()
            guard let data, let image = decode(data, tier: tier), try ReaderLibrary.FileStamp(local) == stamp else { return nil }
            remember(image, name)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            if writes.withLock({ $0 = ($0 + 1) % 32; return $0 == 1 }) { prune() }
            return image
        }
    }

    private func remember(_ image: CGImage, _ name: String) {
        memory.withLock { $0.setObject(image, forKey: name as NSString, cost: image.bytesPerRow * image.height) }
    }

    private func decode(_ data: Data, tier: ReaderCoverTier) -> CGImage? {
        guard data.count <= tier.byteLimit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...Int(tier.bounds.width)).contains(w), (1...Int(tier.bounds.height)).contains(h) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    private func prune() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var total = 0
        let entries = files.compactMap { file -> (URL, Date, Int)? in
            guard file.pathExtension == "jpg", let values = try? file.resourceValues(forKeys: keys),
                  values.isRegularFile == true, let size = values.fileSize else { return nil }
            return (file, values.contentModificationDate ?? .distantPast, size)
        }
        for (file, _, size) in entries.sorted(by: { $0.1 > $1.1 }) {
            total += size
            if total > 128 * 1024 * 1024 { try? FileManager.default.removeItem(at: file) }
        }
    }
}
