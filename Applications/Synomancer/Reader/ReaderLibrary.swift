import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

actor ReaderLibrary {
    static let shared = ReaderLibrary()
    static let maximumBookSize: Int64 = 2 * 1024 * 1024 * 1024
    private static let partitionKey = "readerActiveCloudPartition"
    private static let adoptionKey = "readerOfflineLibraryAdopted"
    private let customRoot: URL?
    private var partition: String?
    private var database: ReaderDatabase?

    init(root: URL? = nil) {
        customRoot = root
        if root == nil, let saved = UserDefaults.standard.string(forKey: Self.partitionKey),
           ReaderCloudMerge.isFingerprint(saved) {
            partition = saved
        }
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
            defaults.set(key, forKey: Self.partitionKey)
        }
        return ReaderLibrary(root: target)
    }

    func detachCloudPartition() {
        guard customRoot == nil else { return }
        database = nil
        partition = nil
        UserDefaults.standard.removeObject(forKey: Self.partitionKey)
    }

    func activeCloudPartition() -> String? { partition }

    func currentLibrary() throws -> ReaderLibrary { ReaderLibrary(root: try root()) }

    func indexedSearchUnits(for document: ReaderSearchDocument) throws -> Set<Int> {
        try Task.checkCancellation()
        return try store().indexedSearchUnits(for: document)
    }

    func indexSearchUnit(_ unit: Int, passages: [String], in document: ReaderSearchDocument) throws {
        try Task.checkCancellation()
        try store().indexSearchUnit(unit, passages: passages, in: document)
    }

    func clearSearchIndex(for document: ReaderSearchDocument) throws {
        try Task.checkCancellation()
        try store().clearSearchIndex(for: document)
    }

    func searchIndexedText(_ query: String, in document: ReaderSearchDocument,
                           unit: Int?, limit: Int) throws -> [ReaderSearchHit] {
        try Task.checkCancellation()
        return try store().searchIndexedText(query, in: document, unit: unit, limit: limit)
    }

    func webAppearance(for bookID: String) throws -> ReaderWebAppearance {
        try store().webAppearance(for: bookID)
    }

    func saveWebAppearance(_ appearance: ReaderWebAppearance, for bookID: String) throws {
        try Task.checkCancellation()
        guard ReaderWebAppearance.textSizes.contains(appearance.textSize) else {
            throw ReaderFailure.storage(String(localized: "Text size is outside the supported range."))
        }
        try store().saveWebAppearance(appearance, for: bookID)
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
        for component in [name, "Books", "PDF Revisions"] {
            let source = base.appending(path: component)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: scratch.appending(path: component))
            }
        }
        try FileManager.default.moveItem(at: scratch, to: target)
    }

    func snapshot() throws -> ReaderLibrarySnapshot {
        let database = try store()
        let books = try database.read(.book, as: ReaderBook.self)
        let uploaded = try database.uploadedReadingFiles()
        let cloudBooks = Set(books.lazy.filter { book in
            uploaded.books.contains(book.id) && (book.pdfRevisionID.map(uploaded.revisions.contains) ?? true)
        }.map(\.id))
        let root = try root()
        let originals = root.appending(path: "Books", directoryHint: .isDirectory)
        let revisions = root.appending(path: "PDF Revisions", directoryHint: .isDirectory)
        let generations = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0.generation.number) })
        var localOriginals = Set<String>()
        var localBooks = Set<String>()
        for book in books where FileManager.default.isReadableFile(atPath: Self.fileURL(book, in: originals).path) {
            localOriginals.insert(book.id)
            if let id = book.pdfRevisionID {
                guard let revision = try pdfRevision(id, for: book.id), revision.file.isValid,
                      FileManager.default.isReadableFile(atPath: revisions.appending(path: "\(revision.file.fingerprint).pdf").path)
                else { continue }
            }
            localBooks.insert(book.id)
        }
        return try ReaderLibrarySnapshot(
            books: books,
            collections: database.read(.collection, as: ReaderCollection.self),
            entries: database.read(.membership, as: ReaderCollectionEntry.self).filter {
                generations[$0.bookID] == ($0.libraryGeneration ?? 0)
            },
            bookmarks: database.read(.bookmark, as: ReaderBookmark.self).filter {
                generations[$0.bookID] == ($0.libraryGeneration ?? 0)
            },
            localBooks: localBooks,
            localOriginals: localOriginals,
            cloudBooks: cloudBooks)
    }

    func freezeBackup() throws -> ReaderBackupSnapshot {
        let workspace = try ReaderBackupWorkspace()
        let libraryRoot = try root()
        let database = try store()
        return try database.transaction {
            let catalog = try ReaderBackupCatalog(records: database.backupRecords())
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
        for book in contents.catalog.books {
            try Task.checkCancellation()
            let file = contents.workspace.file(ReaderFileIdentity(book))
            guard try Self.detectFormat(file, size: book.bytes) == book.format
            else { throw ReaderBackupError.invalidArchive }
            if book.format == .pdf {
                guard let document = PDFDocument(url: file), document.isLocked || document.pageCount > 0
                else { throw ReaderBackupError.invalidArchive }
            }
        }
        for revision in contents.catalog.revisions {
            try Task.checkCancellation()
            guard let document = PDFDocument(url: contents.workspace.file(revision.file)),
                  !document.isEncrypted, document.pageCount == revision.pages.count
            else { throw ReaderBackupError.invalidArchive }
        }
        let database = try store()
        let libraryRoot = try root()
        return try database.transaction {
            var existing: [ReaderBackupRecord.Key: Data] = [:]
            var conflicts: [ReaderBackupRecord] = []
            for record in contents.catalog.records {
                guard let current = try database.currentPayload(of: record) else { continue }
                existing[record.key] = current
                if !ReaderCloudMerge.equivalent(current, record.payload) { conflicts.append(record) }
            }
            return ReaderBackupPreview(contents: contents, libraryRoot: libraryRoot,
                                       existing: existing, conflicts: conflicts)
        }
    }

    func restoreBackup(_ preview: ReaderBackupPreview, replaceConflicts: Bool) throws {
        guard try root() == preview.libraryRoot else { throw ReaderFailure.cloudAccountChanged }
        let database = try store()
        let contents = preview.contents
        var installed: [URL] = []
        do {
            try database.transaction {
                let manager = FileManager.default
                for record in contents.catalog.records {
                    let current = try database.currentPayload(of: record)
                    guard ReaderCloudMerge.equivalent(current, preview.existing[record.key])
                    else { throw ReaderBackupError.libraryChanged }
                    if ReaderCloudMerge.equivalent(current, record.payload) { continue }
                    // Revision IDs identify immutable files and page maps.
                    if current == nil || (replaceConflicts && record.kind != .pdfRevision) {
                        try database.savePayload(record.payload, kind: record.kind, id: record.id)
                    }
                }
                for (identity, target) in try backupFiles(contents.catalog, root: preview.libraryRoot) {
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
                    do { try manager.linkItem(at: source, to: stage) }
                    catch {
                        let (fingerprint, size) = try Self.copyAndHash(source: source, destination: stage)
                        guard fingerprint == identity.fingerprint, size == identity.bytes
                        else { throw ReaderBackupError.invalidArchive }
                    }
                    try manager.moveItem(at: stage, to: target)
                    installed.append(target)
                }
                try Task.checkCancellation()
            }
        } catch {
            for file in installed { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    private func backupFiles(_ catalog: ReaderBackupCatalog, root: URL) throws -> [(ReaderFileIdentity, URL)] {
        let originals = root.appending(path: "Books", directoryHint: .isDirectory)
        let revisions = try revisionDirectory()
        return catalog.books.map { (ReaderFileIdentity($0), Self.fileURL($0, in: originals)) }
            + catalog.revisions.map { ($0.file, revisions.appending(path: "\($0.file.fingerprint).pdf")) }
    }

    func importBook(from source: URL) throws -> ReaderBook {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let staging = directory.appending(path: ".\(UUID().uuidString).import")
        defer { try? FileManager.default.removeItem(at: staging) }

        let (fingerprint, size) = try Self.copyAndHash(source: source, destination: staging)
        let format = try Self.detectFormat(staging, size: size)
        let database = try store()
        var book: ReaderBook
        if let existing = try database.read(.book, as: ReaderBook.self).first(where: { $0.id == fingerprint }) {
            book = existing
            book.removedAt = nil
        } else {
            book = ReaderBook(
                id: fingerprint, format: format, bytes: size, addedAt: Date(),
                title: source.deletingPathExtension().lastPathComponent, author: "")
            if let closed = try database.latestClosedGeneration(for: fingerprint) {
                guard closed < Int(Int32.max) else { throw ReaderFailure.invalidCloudData }
                book.libraryGeneration = closed + 1
            }
            if format == .pdf {
                guard let document = PDFDocument(url: staging), document.isLocked || document.pageCount > 0 else {
                    throw ReaderFailure.invalidFormat
                }
                book.requiresPassword = document.isLocked
                if !document.isLocked {
                    if let title = document.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String,
                       !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        book.title = title
                    }
                    book.author = document.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String ?? ""
                    if document.allowsCopying, let page = document.page(at: 0)?.pageRef {
                        book.coverPreview = Self.pdfCover(page)
                    }
                }
            }
        }
        let destination = Self.fileURL(book, in: directory)
        let needsFile = !FileManager.default.fileExists(atPath: destination.path)
        if needsFile { try FileManager.default.moveItem(at: staging, to: destination) }
        do {
            try database.transaction { try database.save(book, kind: .book, id: book.id) }
        } catch {
            if needsFile { try? FileManager.default.removeItem(at: destination) }
            throw error
        }
        return book
    }

    func file(for book: ReaderBook) throws -> URL {
        guard book.generation.isValid else { throw ReaderFailure.invalidCloudData }
        guard try !store().isClosed(book.generation) else { throw ReaderFailure.missingBook }
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let url = Self.fileURL(book, in: directory)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw ReaderFailure.missingBook }
        return url
    }

    func pdfRevision(_ id: String, for bookID: String) throws -> ReaderPDFRevision? {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self),
              let revision = try database.read(.pdfRevision, id: id, as: ReaderPDFRevision.self),
              revision.bookID == bookID, (revision.libraryGeneration ?? 0) == book.generation.number else { return nil }
        return revision
    }

    func pdfRevisions(for bookID: String) throws -> [ReaderPDFRevision] {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self) else { return [] }
        return try database.read(.pdfRevision, as: ReaderPDFRevision.self)
            .filter { $0.bookID == bookID && ($0.libraryGeneration ?? 0) == book.generation.number }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func file(for revision: ReaderPDFRevision) throws -> URL {
        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
        guard try !store().isClosed(scope) else { throw ReaderFailure.missingBook }
        let url = try revisionFile(for: revision.file)
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw ReaderFailure.missingBook }
        return url
    }

    func savePDFRevision(from source: URL, bookID: String, expectedParent: String?, pages: [String],
                         expectedGeneration: Int = 0)
        throws -> ReaderPDFRevision {
        guard !pages.isEmpty, pages.count <= ReaderPDFRevision.maximumPages,
              pages.allSatisfy(ReaderPDFAnchor.valid), Set(pages).count == pages.count,
              let document = PDFDocument(url: source), !document.isEncrypted, document.pageCount == pages.count
        else { throw ReaderFailure.unsupportedPDFEdit }
        let directory = try revisionDirectory()
        let stage = directory.appending(path: ".\(UUID().uuidString).revision")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (fingerprint, size) = try Self.copyAndHash(source: source, destination: stage)
        let file = ReaderFileIdentity(fingerprint: fingerprint, bytes: size)
        let target = try revisionFile(for: file)
        let database = try store()
        var published = false
        do {
            return try database.transaction {
                guard var book = try database.read(.book, id: bookID, as: ReaderBook.self),
                      book.format == .pdf, book.removedAt == nil, book.generation.number == expectedGeneration
                else { throw ReaderFailure.missingBook }
                guard book.pdfRevisionID == expectedParent else { throw ReaderFailure.pdfRevisionChanged }
                if !FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.moveItem(at: stage, to: target)
                    published = true
                }
                let revision = ReaderPDFRevision(id: UUID().uuidString, bookID: bookID, parentID: expectedParent,
                                                  file: file, pages: pages, createdAt: Date(),
                                                  libraryGeneration: book.libraryGeneration)
                try database.save(revision, kind: .pdfRevision, id: revision.id)
                book.pdfRevisionID = revision.id
                try database.save(book, kind: .book, id: bookID)
                return revision
            }
        } catch {
            if published { try? FileManager.default.removeItem(at: target) }
            throw error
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
                guard let revision = try pdfRevision(id, for: bookID) else { throw ReaderFailure.missingBook }
                _ = try file(for: revision)
            }
            book.pdfRevisionID = id
            try database.save(book, kind: .book, id: bookID)
        }
    }

    func cachedPDFRecognition(_ fingerprint: String) throws -> [ReaderPDFRecognizedLine] {
        let url = try pdfRecognitionFile(fingerprint)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([ReaderPDFRecognizedLine].self, from: Data(contentsOf: url))
    }

    func savePDFRecognition(_ lines: [ReaderPDFRecognizedLine], fingerprint: String)
        throws -> [ReaderPDFRecognizedLine] {
        let url = try pdfRecognitionFile(fingerprint)
        let cached = try cachedPDFRecognition(fingerprint)
        let merged = ReaderPDFRecognition.merge(cached, adding: lines)
        try JSONEncoder().encode(merged).write(to: url, options: .atomic)
        return merged
    }

    private func pdfRecognitionFile(_ fingerprint: String) throws -> URL {
        guard ReaderCloudMerge.isFingerprint(fingerprint) else { throw ReaderFailure.invalidCloudData }
        let folder = try root().appending(path: "PDF Recognition", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "\(fingerprint).json")
    }

    func installCloudRevision(_ source: URL, for revision: ReaderPDFRevision) throws -> URL {
        guard try canDownload(.init(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)),
              try pdfRevision(revision.id, for: revision.bookID) == revision else { throw ReaderFailure.missingBook }
        let target = try revisionFile(for: revision.file)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let stage = target.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (hash, size) = try Self.copyAndHash(source: source, destination: stage)
        guard hash == revision.file.fingerprint, size == revision.file.bytes,
              let document = PDFDocument(url: stage), !document.isEncrypted,
              document.pageCount == revision.pages.count else { throw ReaderFailure.invalidCloudData }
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
        guard book.generation.isValid else { throw ReaderFailure.invalidCloudData }
        guard try canDownload(book.generation) else { throw ReaderFailure.missingBook }
        let directory = try root().appending(path: "Books", directoryHint: .isDirectory)
        let target = Self.fileURL(book, in: directory)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let stage = directory.appending(path: ".\(UUID().uuidString).download")
        defer { try? FileManager.default.removeItem(at: stage) }
        let (hash, size) = try Self.copyAndHash(source: source, destination: stage)
        guard hash == book.id, size == book.bytes, try Self.detectFormat(stage, size: size) == book.format else {
            throw ReaderFailure.invalidCloudData
        }
        try FileManager.default.moveItem(at: stage, to: target)
        return target
    }

    func removeDownloadedFile(_ book: ReaderBook) throws {
        guard try store().canEvictBook(book.id) else { throw ReaderFailure.cloudFileNotReady }
        let url = try file(for: book)
        try FileManager.default.removeItem(at: url)
    }

    func pendingCloudChanges(limit: Int = 100) throws -> [ReaderPendingChange] {
        try store().pendingChanges(limit: limit)
    }

    func cloudSystemFields(for change: ReaderPendingChange) throws -> Data? {
        try store().cloudSystemFields(kind: change.kind, id: change.id)
    }

    func isPDFRevisionOnCloud(_ id: String) throws -> Bool {
        try store().cloudSystemFields(kind: .pdfRevision, id: id)?.isEmpty == false
    }

    func cloudUpload(for change: ReaderPendingChange) throws -> ReaderCloudUpload? {
        try store().cloudUpload(for: change)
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

    func advanceCloudCheckpoint(_ account: String, to data: Data) throws -> Bool {
        try store().advanceCloudCheckpoint(account: account, checkpoint: data)
    }

    func resetCloudCheckpoint(_ account: String) throws {
        try store().resetCloudCheckpoint(account: account)
    }

    func resolveCloudConflict(_ item: ReaderRemoteRecord) throws {
        try store().resolveServerConflict(item)
    }

    private func canDownload(_ generation: ReaderBookGeneration) throws -> Bool {
        guard let book = try store().read(.book, id: generation.bookID, as: ReaderBook.self) else { return false }
        return book.generation == generation && book.removedAt == nil
    }

    func updateMetadata(_ bookID: String, title: String, author: String) throws {
        try changeBook(bookID) {
            if !title.isEmpty { $0.title = title }
            $0.author = author
            $0.metadataEdited = true
        }
    }

    func updatePublicationPreview(_ bookID: String, title: String?, author: String?, cover: Data?,
                                  expectedGeneration: Int = 0) throws {
        try changeBook(bookID, expectedGeneration: expectedGeneration) {
            if $0.metadataEdited != true {
                if let title, !title.isEmpty { $0.title = String(title.prefix(512)) }
                if let author, !author.isEmpty { $0.author = String(author.prefix(512)) }
            }
            if let cover, cover.count <= 48 * 1024 { $0.coverPreview = cover }
        }
    }

    func setStatus(_ status: ReaderStatus, for bookID: String) throws {
        try changeBook(bookID) { $0.status = status }
    }

    func setRemoved(_ removed: Bool, for bookID: String) throws {
        try setRemoved(removed, for: [bookID])
    }

    func setRemoved(_ removed: Bool, for bookIDs: Set<String>) throws {
        let database = try store()
        let date = removed ? Date() : nil
        try database.transaction {
            for id in bookIDs.sorted() {
                guard var book = try database.read(.book, id: id, as: ReaderBook.self),
                      (book.removedAt != nil) != removed else { continue }
                book.removedAt = date
                try database.save(book, kind: .book, id: id)
            }
        }
    }

    func closeDeletedBook(_ generation: ReaderBookGeneration) throws {
        try store().closeDeletedBook(generation)
    }

    func savePosition(_ location: ReaderLocation, for bookID: String, reachedEnd: Bool,
                      expectedGeneration: Int = 0) throws {
        try Task.checkCancellation()
        try changeBook(bookID, expectedGeneration: expectedGeneration) {
            guard $0.removedAt == nil, $0.location != location else { return }
            $0.location = location
            $0.alternateLocation = nil
            $0.lastReadAt = Date()
            if reachedEnd {
                $0.status = .finished
            } else if $0.status == .unread || $0.status == .wantToRead {
                $0.status = .reading
            }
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
            var position = (current.map(\.order).max() ?? 0) + 1
            for id in bookIDs where included.insert(id).inserted {
                guard let book = try database.read(.book, id: id, as: ReaderBook.self), book.removedAt == nil
                else { continue }
                let member = ReaderCollectionEntry(collectionID: collectionID, bookID: id, order: position,
                                                   libraryGeneration: book.libraryGeneration)
                try database.save(member, kind: .membership, id: member.id)
                position += 1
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

    func moveBook(_ bookID: String, before neighborID: String?, in collectionID: String) throws {
        let database = try store()
        try database.transaction {
            let current = try currentMemberships(in: collectionID, database: database)
                .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
            guard var entry = current.first(where: { $0.bookID == bookID }), neighborID != bookID else { return }
            var others = current.filter { $0.bookID != bookID }
            let index = neighborID.flatMap { neighbor in others.firstIndex { $0.bookID == neighbor } } ?? others.count
            let previous = index == 0 ? (others.first?.order ?? 0) - 2 : others[index - 1].order
            let next = index == others.count ? previous + 2 : others[index].order
            let midpoint = previous + (next - previous) / 2
            if midpoint > previous && midpoint < next {
                entry.order = midpoint
                try database.save(entry, kind: .membership, id: entry.id)
            } else {
                others.insert(entry, at: index)
                for (index, var item) in others.enumerated() {
                    item.order = Double(index)
                    try database.save(item, kind: .membership, id: item.id)
                }
            }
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
        let database = try store()
        try database.transaction { try database.remove(.bookmark, id: id) }
    }

    func pdfMarks(for bookID: String) throws -> [ReaderPDFMark] {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self) else { return [] }
        return try database.read(.pdfMark, as: ReaderPDFMark.self).filter {
            $0.bookID == bookID && ($0.libraryGeneration ?? 0) == book.generation.number
        }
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
                    try database.save(after, kind: .pdfMark, id: after.id)
                } else {
                    try database.remove(.pdfMark, id: mark.id)
                }
            }
        }
    }

    func textMarks(for bookID: String) throws -> [ReaderTextMark] {
        let database = try store()
        guard let book = try database.read(.book, id: bookID, as: ReaderBook.self) else { return [] }
        return try database.read(.textMark, as: ReaderTextMark.self).filter {
            $0.bookID == bookID && ($0.libraryGeneration ?? 0) == book.generation.number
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

    func updateTextMark(_ id: String, note: String, color: ReaderTextMark.Color) throws {
        guard note.utf8.count <= 32 * 1024 else { throw ReaderFailure.invalidCloudData }
        let database = try store()
        try database.transaction {
            try database.updateTextMark(id, note: note, color: color)
        }
    }

    func deleteTextMark(_ id: String) throws {
        let database = try store()
        try database.transaction { try database.remove(.textMark, id: id) }
    }

    private func changeBook(_ id: String, expectedGeneration: Int? = nil, _ update: (inout ReaderBook) -> Void) throws {
        let database = try store()
        try database.transaction {
            guard var value = try database.read(.book, as: ReaderBook.self).first(where: { $0.id == id }) else { return }
            if let expectedGeneration, expectedGeneration != value.generation.number { return }
            let before = value
            update(&value)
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
        let value = try ReaderDatabase(url: root().appending(path: "Library.sqlite"))
        database = value
        return value
    }

    private static func fileURL(_ book: ReaderBook, in directory: URL) -> URL {
        let filename = book.generation.number > 0 ? "\(book.id).\(book.generation.number)" : book.id
        return directory.appending(path: filename).appendingPathExtension(book.format.rawValue)
    }

    private static func pdfCover(_ page: CGPDFPage) -> Data? {
        let width = 144
        let height = 200
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        guard let surface = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        surface.setFillColor(CGColor(gray: 1, alpha: 1))
        surface.fill(target)
        surface.concatenate(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        surface.drawPDFPage(page)
        guard let image = surface.makeImage() else { return nil }
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination), buffer.length <= 48 * 1024 else { return nil }
        return buffer as Data
    }

    private static func copyAndHash(source: URL, destination: URL) throws -> (String, Int64) {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw ReaderFailure.storage(String(localized: "Could not create a temporary book file."))
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let result = try hashBookFile(source, copyingTo: output)
        try output.synchronize()
        return result
    }

    private static func hashBookFile(_ source: URL, copyingTo output: FileHandle? = nil) throws -> (String, Int64) {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while let block = try input.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            size += Int64(block.count)
            guard size <= maximumBookSize else { throw ReaderFailure.oversizedBook }
            hash.update(data: block)
            try output?.write(contentsOf: block)
        }
        return (hash.finalize().map { String(format: "%02x", $0) }.joined(), size)
    }

    private static func detectFormat(_ url: URL, size: Int64) throws -> ReaderFormat {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let header = try file.read(upToCount: 1024) ?? Data()
        if header.range(of: Data("%PDF-".utf8)) != nil { return .pdf }
        if header.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            guard header.count >= 58, header[8] == 0, header[9] == 0, header[26] == 8, header[27] == 0,
                  header[28] == 0, header[29] == 0, header[30..<58] == Data("mimetypeapplication/epub+zip".utf8)
            else { throw ReaderFailure.invalidFormat }
            return .epub
        }
        if header.count >= 82, header[60..<68] == Data("BOOKMOBI".utf8) {
            let offset = header[78..<82].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            guard size >= 40, offset >= 86, offset <= UInt64(size - 40) else {
                throw ReaderFailure.invalidFormat
            }
            try file.seek(toOffset: offset)
            let mobi = try file.read(upToCount: 40) ?? Data()
            guard mobi.count == 40, mobi[16..<20] == Data("MOBI".utf8) else { throw ReaderFailure.invalidFormat }
            guard mobi[12] == 0 && mobi[13] == 0 else { throw ReaderFailure.protectedBook }
            guard mobi[36..<40].reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == 8 else {
                throw ReaderFailure.invalidFormat
            }
            return .azw3
        }
        throw ReaderFailure.invalidFormat
    }
}
