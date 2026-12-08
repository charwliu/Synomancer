import CloudKit
import CryptoKit
import Foundation

#if !READER_LIBRARY_TESTS
@main
#endif
struct ReaderCloudAssetJournalTests {
    static func main() async throws {
        let filesRoot = try ReaderBackupWorkspace()
        let server = SimulatedAssetServer(assets: filesRoot.directory)
        let catalog = CKRecordZone.ID(zoneName: "SyntheticCatalog")
        let files = CKRecordZone.ID(zoneName: "SyntheticFiles")
        let journal = ReaderCloudAssetJournal(catalogZone: catalog, fileZone: files, records: server.access)
        let first = ReaderBookGeneration(bookID: fingerprint("a"), number: 0)
        let replacement = ReaderBookGeneration(bookID: first.bookID, number: 1)
        let otherBook = ReaderBookGeneration(bookID: fingerprint("b"), number: 0)
        let original = ReaderFileIdentity(fingerprint: first.bookID, bytes: 17 * 1024 * 1024)
        let revision = ReaderFileIdentity(fingerprint: fingerprint("c"), bytes: 1024)
        let neverUploaded = ReaderFileIdentity(fingerprint: fingerprint("d"), bytes: 8192)
        try await journal.register(original, for: first)
        try await journal.register(original, for: first)
        try await journal.register(revision, for: first)
        try await journal.register(neverUploaded, for: first)
        _ = try await journal.saveFileRecord(chunk(journal, original, first), for: first)
        _ = try await journal.saveFileRecord(chunk(journal, revision, first), for: first)
        _ = try await journal.saveFileRecord(manifest(journal, revision, first), for: first)
        for generation in [replacement, otherBook] {
            try await journal.register(original, for: generation)
            _ = try await journal.saveFileRecord(chunk(journal, original, generation), for: generation)
        }

        let closure = catalogRecord("closed", scope: first, zone: catalog)
        _ = try await journal.publish(closure, for: first, closing: true)
        try await expectClosed {
            _ = try await journal.publish(catalogRecord("late publication", scope: first, zone: catalog), for: first)
        }
        try await expectClosed { try await journal.register(original, for: first) }
        let remainingAfterAbsent = try await journal.reap(first, limit: 1)
        precondition(!remainingAfterAbsent)
        let beforeInterruption = await server.contains(chunk(journal, revision, first).recordID)
        precondition(beforeInterruption)
        await server.failNextDeletion()
        do {
            _ = try await journal.reap(first, limit: 1)
            preconditionFailure("An interrupted cleanup reported completion")
        } catch SimulatedAssetServer.Failure.interrupted {}

        let reopened = ReaderCloudAssetJournal(catalogZone: catalog, fileZone: files, records: server.access)
        let partial = try await reopened.reap(first, limit: 1)
        precondition(!partial)
        let removedManifest = await server.contains(manifest(journal, revision, first).recordID)
        let firstStillQueued = await server.contains(chunk(journal, original, first).recordID)
        precondition(!removedManifest && firstStillQueued)
        let finished = try await reopened.reap(first, limit: 1)
        let repeated = try await reopened.reap(first)
        precondition(finished && repeated)
        for generation in [replacement, otherBook] {
            let kept = await server.contains(chunk(journal, original, generation).recordID)
            precondition(kept)
        }
        let obsolete = await server.contains(chunk(journal, original, first).recordID)
        precondition(!obsolete)

        let racing = ReaderBookGeneration(bookID: fingerprint("e"), number: 0)
        let adversarialFile = ReaderFileIdentity(fingerprint: racing.bookID, bytes: 1024)
        try await journal.register(adversarialFile, for: racing)
        await server.beforeNextChunkSave {
            _ = try await reopened.publish(catalogRecord("closed", scope: racing, zone: catalog),
                                           for: racing, closing: true)
            let cleaned = try await reopened.reap(racing)
            precondition(cleaned)
        }
        let racingChunk = chunk(journal, adversarialFile, racing)
        try await expectClosed { _ = try await journal.saveFileRecord(racingChunk, for: racing) }
        let leaked = await server.contains(racingChunk.recordID)
        precondition(!leaked)
        try await checkLegacyMigration(root: filesRoot.directory, server: server, journal: journal)
        try await checkCatalogBeforeOriginal(root: filesRoot.directory, server: server, journal: journal)
        try await checkNoteAttachmentTransfer(root: filesRoot.directory, server: server, journal: journal)
        try await checkNoteAttachmentRecovery(root: filesRoot.directory, server: server, journal: journal)
        try await checkNoteAttachmentReclamation(root: filesRoot.directory, server: server, journal: journal)
        try await checkDownloadResumption(root: filesRoot.directory, server: server, journal: journal)
        print("Cloud asset checks passed for catalog-first publication, interrupted transfers, legacy migration, and scope isolation")
    }

    private static func checkDownloadResumption(root: URL, server: SimulatedAssetServer, journal: ReaderCloudAssetJournal)
        async throws {
        let chunkSize = ReaderCloudAssetJournal.chunkSize
        var bytes = Data(repeating: 0xa7, count: chunkSize)
        bytes.append(contentsOf: [0x17, 0xc5, 0x6a])
        let file = ReaderFileIdentity(fingerprint: digest(bytes), bytes: Int64(bytes.count))
        let scope = ReaderBookGeneration(bookID: file.fingerprint, number: 2)
        let source = root.appending(path: "Download checkpoint input")
        try bytes.write(to: source)
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        try await transfer.ensureFile(file, for: scope, source: source)
        let first = journal.fileRecordID(file, scope: scope, suffix: "0")
        let last = journal.fileRecordID(file, scope: scope, suffix: "1")
        let files = FileManager.default

        enum Interruption {
            case uncommittedTail, damagedPayload, forgedCheckpoint
        }
        for (index, scenario) in [Interruption.uncommittedTail, .damagedPayload, .forgedCheckpoint].enumerated() {
            let accountRoot = root.appending(path: "Download account \(index)")
            let directory = ReaderCloudDownloadCache.bookDirectory(in: accountRoot, scope: scope)
            let cache = ReaderCloudDownloadCache(directory: directory.appending(path: "\(file.fingerprint).scoped"))
            let destination = root.appending(path: "Resumed output \(index)")
            let initialFetches = await server.bodyFetchCount(first)
            await server.failNextBodyFetch(last)
            do {
                _ = try await transfer.download(file, for: scope, to: destination, cacheDirectory: directory)
                preconditionFailure("The interrupted transfer reported success")
            } catch SimulatedAssetServer.Failure.interrupted {}
            precondition(!files.fileExists(atPath: destination.path))
            let saved = try Data(contentsOf: cache.payload)
            precondition(saved == bytes.prefix(chunkSize))
            precondition(cache.verifiedChunks(maximum: 2) == [digest(saved)])
            switch scenario {
            case .uncommittedTail:
                let payload = try FileHandle(forWritingTo: cache.payload)
                try payload.seekToEnd()
                try payload.write(contentsOf: Data(repeating: 0xff, count: 512))
                try payload.close()
            case .damagedPayload, .forgedCheckpoint:
                var damaged = saved
                damaged[damaged.startIndex] ^= 0xff
                try damaged.write(to: cache.payload)
                if scenario == .forgedCheckpoint {
                    try cache.saveVerifiedChunks([digest(damaged)])
                }
            }

            let reopened = ReaderCloudAssetTransfer(journal: journal)
            _ = try await reopened.download(file, for: scope, to: destination, cacheDirectory: directory)
            let actual = try Data(contentsOf: destination)
            let firstFetches = await server.bodyFetchCount(first) - initialFetches
            precondition(actual == bytes)
            precondition(firstFetches == (scenario == .uncommittedTail ? 1 : 2))
            precondition(!files.fileExists(atPath: cache.directory.path))
        }
        print("Book download checkpoints reused verified chunks, dropped uncommitted bytes and recovered from payload and digest corruption")
    }

    #if READER_LIBRARY_TESTS
    static func checkFullVolumeDownload(_ root: URL, pdf: URL, fixtures: URL,
                                        fillVolume: @Sendable (URL) throws -> Void) async throws {
        let files = FileManager.default
        let sender = ReaderLibrary(root: fixtures.appending(path: "Sender"))
        var imported = try await sender.importBook(from: pdf)
        imported.originalFileUploaded = false
        let book = imported
        let file = ReaderFileIdentity(book)
        let scope = book.generation
        let server = SimulatedAssetServer(assets: fixtures)
        let journal = ReaderCloudAssetJournal(catalogZone: .init(zoneName: "FullVolumeCatalog"),
                                              fileZone: .init(zoneName: "FullVolumeFiles"), records: server.access)
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        try await transfer.ensureFile(file, for: scope, source: pdf)

        let peer = ReaderLibrary(root: root)
        let record = ReaderPendingChange(kind: .book, id: book.id, version: "disk-pressure",
                                         payload: try JSONEncoder().encode(book))
        _ = try await peer.applyCloudCatalogPage([.init(change: record, systemFields: Data([1]))],
                                                account: "full-volume", checkpoint: Data([1]))
        let checkpoint = try await peer.bookDownloadCheckpoint(for: scope)
        defer { withExtendedLifetime(checkpoint.lease) {} }
        let cache = ReaderCloudDownloadCache(directory: checkpoint.directory.appending(path: "\(file.fingerprint).scoped"))
        let filler = root.appending(path: "Download Space Pressure")
        defer { try? files.removeItem(at: filler) }
        do {
            _ = try await transfer.withDownloadedFile(file, for: scope, cacheDirectory: checkpoint.directory) { url, _ in
                try fillVolume(filler)
                return try await peer.installCloudFile(url, for: book)
            }
            preconditionFailure("Offline installation succeeded after the volume returned ENOSPC")
        } catch ReaderFailure.insufficientStorage {}

        let expected = try Data(contentsOf: pdf)
        let cached = try Data(contentsOf: cache.payload)
        let chunkSize = ReaderCloudAssetJournal.chunkSize
        let chunks = Int((file.bytes + Int64(chunkSize) - 1) / Int64(chunkSize))
        let books = root.appending(path: "Books")
        let filesDuringFailure = try files.contentsOfDirectory(atPath: books.path)
        let duringFailure = try await peer.snapshot()
        precondition(chunks > 1 && cached == expected && cache.verifiedChunks(maximum: chunks).count == chunks)
        precondition(duringFailure.books.map(\.id) == [book.id] && duringFailure.localOriginals.isEmpty)
        precondition(filesDuringFailure.isEmpty, "Offline installation leaked a file or staging output")

        try files.removeItem(at: filler)
        let reopened = ReaderLibrary(root: root)
        let retry = ReaderCloudAssetTransfer(journal: journal)
        let installed = try await retry.withDownloadedFile(file, for: scope, cacheDirectory: checkpoint.directory) { url, _ in
            try await reopened.installCloudFile(url, for: book)
        }
        let after = try await reopened.snapshot()
        let installedBytes = try Data(contentsOf: installed)
        precondition(installedBytes == expected && after.localOriginals == [book.id]
                     && after.books.first?.originalFileUploaded == true)
        for part in 0..<chunks {
            let id = journal.fileRecordID(file, scope: scope, suffix: String(part))
            let count = await server.bodyFetchCount(id)
            precondition(count == 1, "Verified chunk \(part) was fetched again")
        }
        precondition(!files.fileExists(atPath: cache.directory.path))
        try files.removeItem(at: installed)
        print("Full volume: offline PDF installation preserved all verified chunks and retried without fetching asset bodies again")
    }
    #endif

    private static func checkNoteAttachmentTransfer(root: URL, server: SimulatedAssetServer, journal: ReaderCloudAssetJournal)
        async throws {
        let bytes = Data(repeating: 0xa5, count: ReaderCloudAssetJournal.chunkSize + 1)
        let file = ReaderFileIdentity(fingerprint: digest(bytes), bytes: Int64(bytes.count))
        let attachment = ReaderNoteAttachment(id: UUID(), noteID: UUID(), filename: "Readings.pdf", file: file,
                                               isImage: false, name: "Readings.pdf", revision: try .advancing())
        let source = root.appending(path: "Note attachment input")
        let target = root.appending(path: "Note attachment download")
        let accountRoot = root.appending(path: "Attachment account")
        let cache = ReaderCloudDownloadCache.noteAttachment(in: accountRoot, attachment: attachment)
        let files = FileManager.default
        try bytes.write(to: source)
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        await server.beforeNextChunkSave {
            await server.beforeNextChunkSave { throw SimulatedAssetServer.Failure.interrupted }
        }
        do {
            try await transfer.ensureNoteAttachment(attachment, source: source)
            preconditionFailure("An interrupted attachment reported a complete upload")
        } catch SimulatedAssetServer.Failure.interrupted {}
        let partialManifest = try await transfer.hasNoteAttachmentManifest(attachment)
        precondition(!partialManifest)
        do {
            try await transfer.withDownloadedNoteAttachment(attachment, cache: cache) { url in
                try ReaderCloudAssetTransfer.publishCopy(from: url, to: target)
            }
            preconditionFailure("An attachment without a manifest was downloaded")
        } catch ReaderFailure.cloudFileNotReady {}
        precondition(!files.fileExists(atPath: cache.directory.path))
        try await transfer.ensureNoteAttachment(attachment, source: source)
        let completedManifest = try await transfer.hasNoteAttachmentManifest(attachment)
        precondition(completedManifest)
        var renamed = attachment
        renamed.name = "Renamed.pdf"
        try await transfer.ensureNoteAttachment(renamed, source: nil)
        let prefix = "note-attachment.\(attachment.id.uuidString).\(file.fingerprint)."
        let first = CKRecord.ID(recordName: prefix + "0", zoneID: journal.fileZone)
        let last = CKRecord.ID(recordName: prefix + "1", zoneID: journal.fileZone)
        await server.failNextBodyFetch(last)
        do {
            try await transfer.withDownloadedNoteAttachment(attachment, cache: cache) { url in
                try ReaderCloudAssetTransfer.publishCopy(from: url, to: target)
            }
            preconditionFailure("An interrupted attachment was published")
        } catch SimulatedAssetServer.Failure.interrupted {}
        precondition(!files.fileExists(atPath: target.path))
        let saved = try Data(contentsOf: cache.payload)
        precondition(saved == bytes.prefix(ReaderCloudAssetJournal.chunkSize) && cache.verifiedChunks(maximum: 2) == [digest(saved)])
        let otherAccount = ReaderCloudDownloadCache.noteAttachment(in: root.appending(path: "Other account"), attachment: attachment)
        let sameBytes = ReaderNoteAttachment(id: UUID(), noteID: attachment.noteID, filename: attachment.filename,
                                             file: file, isImage: false, name: attachment.name, revision: attachment.revision)
        let otherAttachment = ReaderCloudDownloadCache.noteAttachment(in: accountRoot, attachment: sameBytes)
        precondition(otherAccount.verifiedChunks(maximum: 2).isEmpty && otherAttachment.verifiedChunks(maximum: 2).isEmpty)

        let reopened = ReaderCloudAssetTransfer(journal: journal)
        do {
            try await reopened.withDownloadedNoteAttachment(renamed, cache: cache) { _ in
                throw ReaderFailure.insufficientStorage
            }
            preconditionFailure("An attachment whose local installation failed was published")
        } catch ReaderFailure.insufficientStorage {}
        precondition((try? Data(contentsOf: cache.payload)) == bytes && cache.verifiedChunks(maximum: 2).count == 2)
        precondition(!files.fileExists(atPath: target.path))
        try await reopened.withDownloadedNoteAttachment(renamed, cache: cache) { url in
            try ReaderCloudAssetTransfer.publishCopy(from: url, to: target)
        }
        let firstFetches = await server.bodyFetchCount(first)
        let lastFetches = await server.bodyFetchCount(last)
        precondition((try? Data(contentsOf: target)) == bytes && firstFetches == 1 && lastFetches == 2)
        precondition(!files.fileExists(atPath: cache.directory.path))
        let empty = ReaderNoteAttachment(id: UUID(), noteID: attachment.noteID, filename: "Empty.txt",
                                          file: .init(fingerprint: digest(Data()), bytes: 0), isImage: false,
                                          name: "Empty.txt", revision: try .advancing())
        try Data().write(to: source)
        try await transfer.ensureNoteAttachment(empty, source: source)
        try await transfer.verifyNoteAttachmentRecovery(empty)
        let emptyDownload = root.appending(path: "Empty attachment download")
        let emptyCache = ReaderCloudDownloadCache.noteAttachment(in: accountRoot, attachment: empty)
        try await transfer.withDownloadedNoteAttachment(empty, cache: emptyCache) { url in
            try ReaderCloudAssetTransfer.publishCopy(from: url, to: emptyDownload)
        }
        precondition((try? Data(contentsOf: emptyDownload)) == Data() && !files.fileExists(atPath: emptyCache.directory.path))
        print("Note attachment downloads reused verified chunks across interruption, renaming and local publish failure")
    }

    private static func checkNoteAttachmentRecovery(root: URL, server: SimulatedAssetServer,
                                                    journal: ReaderCloudAssetJournal) async throws {
        var contents = Data(repeating: 0xa1, count: ReaderCloudAssetJournal.chunkSize)
        contents.append(0xb2)
        let bytes = contents
        let file = ReaderFileIdentity(fingerprint: digest(bytes), bytes: Int64(bytes.count))
        let attachment = ReaderNoteAttachment(id: UUID(), noteID: UUID(), filename: "Recovery.txt", file: file,
                                              isImage: false, name: "Recovery.txt", revision: try .advancing())
        let prefix = "note-attachment.\(attachment.id.uuidString).\(file.fingerprint)."
        let manifest = CKRecord.ID(recordName: prefix + "manifest", zoneID: journal.fileZone)
        let last = CKRecord.ID(recordName: prefix + "1", zoneID: journal.fileZone)
        let source = root.appending(path: "Recovery source")
        try bytes.write(to: source)
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        try await transfer.ensureNoteAttachment(attachment, source: source)
        try await server.access.delete([last])
        let manifestMatches = try await transfer.hasNoteAttachmentManifest(attachment)
        precondition(manifestMatches)
        do {
            try await transfer.verifyNoteAttachmentRecovery(attachment)
            preconditionFailure("A matching manifest with a missing chunk authorized eviction")
        } catch ReaderFailure.cloudFileNotReady {}

        await server.beforeNextChunkSave { await server.failNextBodyFetch(last) }
        do {
            try await transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: { source })
            preconditionFailure("An interrupted post-repair check authorized eviction")
        } catch SimulatedAssetServer.Failure.interrupted {}
        try await transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: {
            preconditionFailure("A complete attachment asked for a local copy")
        })
        try await server.access.delete([manifest])
        try await transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: { source })

        let corruptSource = root.appending(path: "Wrong cloud chunk")
        let corrupt = Data([0xff])
        try corrupt.write(to: corruptSource)
        let chunk = try await server.access.fetch(last, nil)!
        chunk["asset"] = CKAsset(fileURL: corruptSource)
        chunk["fingerprint"] = digest(corrupt)
        _ = try await server.access.save([chunk], [])
        do {
            try await transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: {
                preconditionFailure("A digest mismatch is not a missing cloud record")
            })
            preconditionFailure("Self-consistent chunks with the wrong combined digest authorized eviction")
        } catch ReaderFailure.invalidCloudData {}

        try await server.access.delete([last])
        try await transfer.verifyNoteAttachmentRecovery(attachment, repairMissingFrom: { source })
        try FileManager.default.removeItem(at: source)
        let cache = ReaderCloudDownloadCache.noteAttachment(in: root, attachment: attachment)
        try await transfer.withDownloadedNoteAttachment(attachment, cache: cache) { url in
            let downloaded = try Data(contentsOf: url)
            precondition(downloaded == bytes)
        }
        print("Attachment recovery verified cloud bytes, repaired missing records and kept an independent late download")
    }

    private static func checkNoteAttachmentReclamation(root: URL, server: SimulatedAssetServer,
                                                        journal: ReaderCloudAssetJournal) async throws {
        var payload = Data(repeating: 0x4c, count: ReaderCloudAssetJournal.chunkSize)
        payload.append(contentsOf: [0x2f, 0xe9])
        let bytes = payload
        let file = ReaderFileIdentity(fingerprint: digest(bytes), bytes: Int64(bytes.count))
        func attachment(_ name: String) throws -> ReaderNoteAttachment {
            .init(id: UUID(), noteID: UUID(), filename: name, file: file, isImage: false, name: name,
                  revision: try .advancing())
        }
        func original(_ item: ReaderNoteAttachment, _ suffix: String) -> CKRecord.ID {
            .init(recordName: "note-attachment.\(item.id.uuidString).\(file.fingerprint).\(suffix)", zoneID: journal.fileZone)
        }
        func retained(_ suffix: String) -> CKRecord.ID {
            .init(recordName: "retained-note-content.\(file.fingerprint).\(suffix)", zoneID: journal.fileZone)
        }
        let one = try attachment("Closed note.txt")
        let two = try attachment("Second closed note.txt")
        let three = try attachment("Concurrent upload.txt")
        let source = root.appending(path: "Cloud reclamation source")
        try bytes.write(to: source)
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        for item in [one, two, three] {
            try await transfer.ensureNoteAttachment(item, source: source)
        }

        try await transfer.reclaimNoteAttachment(one, stillUnreferenced: { false })
        let pausedOriginal = await server.contains(original(one, "1"))
        let archived = await server.contains(retained("manifest"))
        precondition(pausedOriginal && archived)
        await server.failNextDeletion(afterRemovingFirst: true)
        do {
            try await transfer.reclaimNoteAttachment(one, stillUnreferenced: { true })
            preconditionFailure("An interrupted sweep claimed success")
        } catch SimulatedAssetServer.Failure.interrupted {}
        let partiallyRemoved = await server.contains(original(one, "0"))
        let remainingChunk = await server.contains(original(one, "1"))
        precondition(!partiallyRemoved && remainingChunk)
        let directReads = await server.bodyFetchCount(original(one, "0"))
        let recovered = ReaderCloudAssetTransfer(journal: journal)
        let cache = ReaderCloudDownloadCache.noteAttachment(in: root, attachment: one)
        try await recovered.withDownloadedNoteAttachment(one, cache: cache) { url in
            let restored = try Data(contentsOf: url)
            precondition(restored == bytes)
        }
        let afterLateDownload = await server.bodyFetchCount(original(one, "0"))
        precondition(directReads == afterLateDownload)
        try await recovered.reclaimNoteAttachment(one, stillUnreferenced: { true })
        try await recovered.reclaimNoteAttachment(one, stillUnreferenced: { true })
        let firstGone = await server.contains(original(one, "0"))
        let lastGone = await server.contains(original(one, "1"))
        let originalReceipt = await server.contains(original(one, "manifest"))
        let otherNoteFiles = await server.contains(original(two, "1"))
        precondition(!firstGone && !lastGone && originalReceipt && otherNoteFiles)

        let secondTail = original(two, "1")
        await server.beforeBodyFetch(secondTail) {
            try await recovered.reclaimNoteAttachment(two, stillUnreferenced: { true })
        }
        let secondCache = ReaderCloudDownloadCache.noteAttachment(in: root, attachment: two)
        try await transfer.withDownloadedNoteAttachment(two, cache: secondCache) { url in
            let restored = try Data(contentsOf: url)
            precondition(restored == bytes)
        }
        let secondSwept = await server.contains(secondTail)
        precondition(!secondSwept)

        let thirdTail = original(three, "1")
        try await server.access.delete([thirdTail])
        await server.beforeNextChunkSave {
            try await recovered.reclaimNoteAttachment(three, stillUnreferenced: { true })
        }
        try await transfer.verifyNoteAttachmentRecovery(three, repairMissingFrom: { source })
        let afterLateUpload = await server.contains(thirdTail)
        precondition(!afterLateUpload)
        try FileManager.default.removeItem(at: source)
        for item in [one, two, three] {
            try await recovered.ensureNoteAttachment(item, source: nil)
            let cache = ReaderCloudDownloadCache.noteAttachment(in: root, attachment: item)
            try await recovered.withDownloadedNoteAttachment(item, cache: cache) { url in
                let restored = try Data(contentsOf: url)
                precondition(restored == bytes)
            }
        }
        for suffix in ["0", "1", "manifest"] {
            let stillRetained = await server.contains(retained(suffix))
            precondition(stillRetained)
        }
        print("Cloud note attachments reclaimed original chunks and restored late reads and writes from shared retained bytes")
    }

    private static func checkCatalogBeforeOriginal(root: URL, server: SimulatedAssetServer, journal: ReaderCloudAssetJournal)
        async throws {
        let bytes = Data(repeating: 0x31, count: ReaderCloudAssetJournal.chunkSize + 1)
        let file = ReaderFileIdentity(fingerprint: digest(bytes), bytes: Int64(bytes.count))
        let scope = ReaderBookGeneration(bookID: file.fingerprint, number: 1)
        let source = root.appending(path: "Catalog-first original")
        try bytes.write(to: source)
        let book = catalogRecord("catalog first", scope: scope, zone: journal.catalogZone)
        book["body"] = Data(#"{"title":"Visible during upload","originalFileUploaded":false}"#.utf8) as NSData
        let initial = try await journal.publish(book, for: scope)

        await server.beforeNextChunkSave {
            await server.beforeNextChunkSave { throw SimulatedAssetServer.Failure.interrupted }
        }
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        do {
            try await transfer.ensureFile(file, for: scope, source: source)
            preconditionFailure("Interrupted original was reported as available")
        } catch SimulatedAssetServer.Failure.interrupted {}
        let catalog = try await journal.records.fetch(initial.recordID, nil)
        let staged = await server.contains(chunk(journal, file, scope).recordID)
        let advertised = await server.contains(manifest(journal, file, scope).recordID)
        precondition(catalog?["body"] as? Data == initial["body"] as? Data && staged && !advertised)
        do {
            _ = try await transfer.download(file, for: scope, to: root.appending(path: "Unavailable original"))
            preconditionFailure("A peer downloaded an original without a verified manifest")
        } catch ReaderFailure.cloudFileNotReady {}

        let resumed = ReaderCloudAssetTransfer(journal: journal)
        let edit = catalogRecord("bookmark during asset upload", scope: scope, zone: journal.catalogZone)
        try await resumed.ensureFile(file, for: scope, source: source) {
            let ready = await server.contains(manifest(journal, file, scope).recordID)
            precondition(!ready)
            _ = try await journal.publish(edit, for: scope)
        }
        let editVisible = await server.contains(edit.recordID)
        precondition(editVisible)
        initial["body"] = Data(#"{"title":"Visible during upload","originalFileUploaded":true}"#.utf8) as NSData
        _ = try await journal.publish(initial, for: scope)
        let target = root.appending(path: "Resumed original")
        _ = try await resumed.download(file, for: scope, to: target)
        let downloaded = try Data(contentsOf: target)
        precondition(downloaded == bytes)
    }

    private static func checkLegacyMigration(root: URL, server: SimulatedAssetServer, journal: ReaderCloudAssetJournal)
        async throws {
        let transfer = ReaderCloudAssetTransfer(journal: journal)
        let first = ReaderBookGeneration(bookID: fingerprint("1"), number: 0)
        let second = ReaderBookGeneration(bookID: fingerprint("2"), number: 0)
        let prefix = Data(repeating: 0x51, count: ReaderCloudAssetJournal.chunkSize)
        let suffix = Data("The last page".utf8)
        let bytes = prefix + suffix
        let file = ReaderFileIdentity(fingerprint: digest(bytes), bytes: Int64(bytes.count))
        try await seedLegacy(file, chunks: [prefix, suffix], root: root, journal: journal)
        let initial = root.appending(path: "Legacy download")
        let source = try await transfer.download(file, for: first, to: initial)
        let initialBytes = try Data(contentsOf: initial)
        precondition(source == .legacy && initialBytes == bytes)

        let positive = ReaderBookGeneration(bookID: first.bookID, number: 1)
        do {
            _ = try await transfer.download(file, for: positive, to: root.appending(path: "Unexpected fallback"))
            preconditionFailure("A new generation read the historical shared asset")
        } catch ReaderFailure.cloudFileNotReady {}

        await server.beforeNextChunkSave {
            await server.beforeNextChunkSave { throw SimulatedAssetServer.Failure.interrupted }
        }
        do {
            try await transfer.migrateLegacyFile(file, for: first)
            preconditionFailure("Migration reported completion before the last chunk was written")
        } catch SimulatedAssetServer.Failure.interrupted {}
        let firstManifest = manifest(journal, file, first).recordID
        let partial = await server.contains(chunk(journal, file, first).recordID)
        let premature = await server.contains(firstManifest)
        precondition(partial && !premature)

        let resumed = ReaderCloudAssetTransfer(journal: journal)
        try await resumed.migrateLegacyFile(file, for: first)
        try await resumed.migrateLegacyFile(file, for: first)
        try await resumed.migrateLegacyFile(file, for: second)
        let verified = root.appending(path: "Scoped download")
        let migratedSource = try await resumed.download(file, for: first, to: verified)
        let migratedBytes = try Data(contentsOf: verified)
        precondition(migratedSource == .scoped && migratedBytes == bytes)
        _ = try await journal.publish(catalogRecord("closed migration", scope: first, zone: journal.catalogZone),
                                      for: first, closing: true)
        let reaped = try await journal.reap(first)
        let oldScoped = await server.contains(firstManifest)
        let peerScoped = await server.contains(manifest(journal, file, second).recordID)
        let legacyShared = await server.contains(legacyID(file, "manifest", journal: journal))
        precondition(reaped && !oldScoped && peerScoped && legacyShared)
        try await expectClosed { try await resumed.migrateLegacyFile(file, for: first) }

        let racing = ReaderBookGeneration(bookID: fingerprint("3"), number: 0)
        await server.beforeNextChunkSave {
            _ = try await journal.publish(catalogRecord("closed mid-migration", scope: racing, zone: journal.catalogZone),
                                          for: racing, closing: true)
            let complete = try await journal.reap(racing)
            precondition(complete)
        }
        try await expectClosed { try await resumed.migrateLegacyFile(file, for: racing) }
        let lateChunk = await server.contains(chunk(journal, file, racing).recordID)
        let sharedAfterRace = await server.contains(legacyID(file, "0", journal: journal))
        precondition(!lateChunk && sharedAfterRace)

        let intended = Data("Expected".utf8)
        let invalid = ReaderFileIdentity(fingerprint: digest(intended), bytes: Int64(intended.count))
        try await seedLegacy(invalid, chunks: [Data("Tampered".utf8)], root: root, journal: journal)
        let damagedDownload = root.appending(path: "Damaged download")
        do {
            _ = try await resumed.download(invalid, for: second, to: damagedDownload)
            preconditionFailure("A legacy download with a wrong whole-file digest was accepted")
        } catch ReaderFailure.invalidCloudData {}
        precondition(!FileManager.default.fileExists(atPath: damagedDownload.path))
        do {
            try await resumed.migrateLegacyFile(invalid, for: second)
            preconditionFailure("Migration published a file with the wrong whole-file digest")
        } catch ReaderFailure.invalidCloudData {}
        let invalidManifest = await server.contains(manifest(journal, invalid, second).recordID)
        let invalidChunk = await server.contains(chunk(journal, invalid, second).recordID)
        precondition(!invalidManifest && !invalidChunk)
    }

    private static func seedLegacy(_ file: ReaderFileIdentity, chunks: [Data], root: URL,
                                   journal: ReaderCloudAssetJournal) async throws {
        let manifest = CKRecord(recordType: "ReaderFileManifestV1", recordID: legacyID(file, "manifest", journal: journal))
        manifest["fingerprint"] = file.fingerprint
        manifest["length"] = file.bytes as NSNumber
        manifest["parts"] = chunks.count as NSNumber
        var records = [manifest]
        for (index, bytes) in chunks.enumerated() {
            let source = root.appending(path: UUID().uuidString)
            try bytes.write(to: source)
            let chunk = CKRecord(recordType: "ReaderFileChunkV1", recordID: legacyID(file, String(index), journal: journal))
            chunk["fingerprint"] = digest(bytes)
            chunk["length"] = bytes.count as NSNumber
            chunk["asset"] = CKAsset(fileURL: source)
            records.append(chunk)
        }
        _ = try await journal.records.save(records, [])
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func legacyID(_ file: ReaderFileIdentity, _ suffix: String, journal: ReaderCloudAssetJournal) -> CKRecord.ID {
        .init(recordName: "\(file.fingerprint).\(suffix)", zoneID: journal.fileZone)
    }

    private static func fingerprint(_ value: Character) -> String { String(repeating: value, count: 64) }

    private static func chunk(_ journal: ReaderCloudAssetJournal, _ file: ReaderFileIdentity,
                              _ scope: ReaderBookGeneration) -> CKRecord {
        CKRecord(recordType: "ReaderFileChunkV1", recordID: journal.fileRecordID(file, scope: scope, suffix: "0"))
    }

    private static func manifest(_ journal: ReaderCloudAssetJournal, _ file: ReaderFileIdentity,
                                 _ scope: ReaderBookGeneration) -> CKRecord {
        CKRecord(recordType: "ReaderFileManifestV1",
                 recordID: journal.fileRecordID(file, scope: scope, suffix: "manifest"))
    }

    private static func catalogRecord(_ name: String, scope: ReaderBookGeneration, zone: CKRecordZone.ID) -> CKRecord {
        CKRecord(recordType: "SyntheticCatalogItem", recordID: .init(recordName: "\(name).\(scope.key)", zoneID: zone))
    }

    private static func expectClosed(_ action: @Sendable () async throws -> Void) async throws {
        do {
            try await action()
            preconditionFailure("A closed generation accepted a write")
        } catch ReaderFailure.cloudBookGenerationClosed {}
    }
}

private actor SimulatedAssetServer {
    enum Failure: Error { case interrupted }

    private static let tag = "fixtureServerTag"
    private let assets: URL
    private var version = 0
    private var records: [CKRecord.ID: CKRecord] = [:]
    private var interruptDeletionAfterRemovingFirst: Bool?
    private var interruptedBodyFetch: CKRecord.ID?
    private var bodyFetches: [CKRecord.ID: Int] = [:]
    private var race: (@Sendable () async throws -> Void)?
    private var bodyFetchRace: (CKRecord.ID, @Sendable () async throws -> Void)?

    init(assets: URL) { self.assets = assets }

    nonisolated var access: ReaderCloudRecordAccess {
        .init(fetch: { id, fields in try await self.fetch(id, fields: fields) },
              save: { records, deleting in try await self.atomicSave(records, deleting: deleting) },
              delete: { ids in try await self.delete(ids) })
    }

    func contains(_ id: CKRecord.ID) -> Bool { records[id] != nil }
    func failNextDeletion(afterRemovingFirst: Bool = false) { interruptDeletionAfterRemovingFirst = afterRemovingFirst }
    func beforeNextChunkSave(_ action: @escaping @Sendable () async throws -> Void) { race = action }

    func failNextBodyFetch(_ id: CKRecord.ID) { interruptedBodyFetch = id }
    func bodyFetchCount(_ id: CKRecord.ID) -> Int { bodyFetches[id, default: 0] }

    func beforeBodyFetch(_ id: CKRecord.ID, _ action: @escaping @Sendable () async throws -> Void) {
        bodyFetchRace = (id, action)
    }

    private func fetch(_ id: CKRecord.ID, fields: [String]?) async throws -> CKRecord? {
        if fields?.contains("asset") == true {
            bodyFetches[id, default: 0] += 1
            if let (target, action) = bodyFetchRace, target == id {
                bodyFetchRace = nil
                try await action()
            }
            if interruptedBodyFetch == id {
                interruptedBodyFetch = nil
                throw Failure.interrupted
            }
        }
        return records[id].map(copy)
    }

    private func atomicSave(_ saving: [CKRecord], deleting: [CKRecord.ID]) async throws -> [CKRecord.ID: CKRecord] {
        if let race, saving.contains(where: { $0.recordType == "ReaderFileChunkV1" }) {
            self.race = nil
            try await race()
        }
        for record in saving {
            let stored = records[record.recordID]
            if (record[Self.tag] as? NSNumber) != (stored?[Self.tag] as? NSNumber) {
                throw ReaderCloudWriteConflict(id: record.recordID, server: stored.map(copy))
            }
        }
        var result: [CKRecord.ID: CKRecord] = [:]
        for pending in saving {
            version += 1
            let saved = copy(pending)
            if let asset = pending["asset"] as? CKAsset, let source = asset.fileURL {
                let stored = assets.appending(path: UUID().uuidString)
                try FileManager.default.copyItem(at: source, to: stored)
                saved["asset"] = CKAsset(fileURL: stored)
            }
            saved[Self.tag] = version as NSNumber
            result[saved.recordID] = copy(saved)
        }
        for id in deleting { records.removeValue(forKey: id) }
        for (id, saved) in result { records[id] = copy(saved) }
        return result
    }

    private func delete(_ ids: [CKRecord.ID]) throws {
        if let afterRemovingFirst = interruptDeletionAfterRemovingFirst {
            interruptDeletionAfterRemovingFirst = nil
            if afterRemovingFirst, let id = ids.first { records.removeValue(forKey: id) }
            throw Failure.interrupted
        }
        for id in ids { records.removeValue(forKey: id) }
    }

    private func copy(_ item: CKRecord) -> CKRecord {
        let value = CKRecord(recordType: item.recordType, recordID: item.recordID)
        for key in item.allKeys() { value[key] = item[key] }
        return value
    }
}
