import AppKit
import CryptoKit
import CloudKit
import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import PDFKit
import SQLite3
import SwiftUI
import Synchronization
import WebKit

#if READER_LIBRARY_TESTS
enum ReaderCloudSession {
    static let catalogZone = CKRecordZone.ID(zoneName: "SyntheticReaderCatalog")
}

@MainActor
final class ReaderCloudController {
    static let shared = ReaderCloudController()
    func requestSync() {}
}

// The session tests control the viewport reports directly.
struct ReaderEPUBReadingSurface: View {
    let session: ReaderEPUBSession
    let acceptsArrows: Bool
    let pageMode: Bool

    var body: some View { EmptyView() }
}

@MainActor
final class SpeechSynthesizer {
    static let shared = SpeechSynthesizer()
    var onRead: ((SpeechReadingStream, UUID) -> Void)?

    func read(_ stream: SpeechReadingStream, for owner: UUID,
              onEmpty: @escaping () -> Void, onInterrupted: @escaping () -> Void) throws {
        guard let onRead else { preconditionFailure("Unexpected narration request") }
        onRead(stream, owner)
    }

    func stopReading(for owner: UUID) {}
}
#endif

private final class HeldImportFile: NSObject, NSFilePresenter, Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let reader = Mutex<(@Sendable ((@Sendable () -> Void)?) -> Void)?>(nil)

    init(url: URL) {
        presentedItemURL = url
    }

    var isHolding: Bool { reader.withLock { $0 != nil } }

    func relinquishPresentedItem(toReader callback: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
        reader.withLock { $0 = callback }
    }

    func release() {
        let callback = reader.withLock { callback in
            let result = callback
            callback = nil
            return result
        }
        presentedItemOperationQueue.addOperation { callback?(nil) }
    }
}

@main
struct ReaderLibraryTests {
    private enum CatalogCrashPoint: String, CaseIterable {
        case staged, beforeCommit, committed
    }

    private static let catalogCrashAccount = "crash-test:catalog"

    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--crash-during-catalog-replay" {
            let arguments = CommandLine.arguments
            let point = CatalogCrashPoint(rawValue: arguments[2])!
            let root = URL(fileURLWithPath: arguments[3])
            let library = ReaderLibrary(root: root)
            let page = try catalogCrashPage(collectionID: arguments[4], version: arguments[5])
            switch point {
            case .staged:
                try await library.stageCloudChanges(page)
            case .beforeCommit:
                try await library.stageCloudChanges(page)
                let database = try ReaderDatabase(url: root.appending(path: "Library.sqlite"))
                try database.transaction {
                    _ = try database.applyStagedCatalogPageInTransaction(account: catalogCrashAccount, checkpoint: Data([2]))
                    terminateCatalogProcess()
                }
            case .committed:
                _ = try await library.applyCloudCatalogPage(page, account: catalogCrashAccount, checkpoint: Data([2]))
            }
            terminateCatalogProcess()
        }
        if CommandLine.arguments.dropFirst().first == "--queue-pdf-edit-and-exit" {
            let arguments = CommandLine.arguments
            let library = ReaderLibrary(root: URL(fileURLWithPath: arguments[2]))
            let scope = ReaderBookGeneration(bookID: arguments[3], number: 0)
            let snapshot = URL(fileURLWithPath: arguments[4])
            let pages = ReaderPDFAnchor.originalPages(count: 2)
            _ = try await library.queuePDFEdit(.rotate([pages[1]], 90), input: snapshot, inserted: nil, scope: scope,
                                               expectedParent: nil, pages: pages)
            _exit(EXIT_SUCCESS)
        }
        if CommandLine.arguments.dropFirst().first == "--commit-pdf-edit-with-write-limit" {
            let arguments = CommandLine.arguments
            try await checkWriteLimitedPDFEdit(root: URL(fileURLWithPath: arguments[2]), bookID: arguments[3])
            return
        }
        if CommandLine.arguments.dropFirst().first == "--full-volume" {
            try await checkFullVolume(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            return
        }
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let home = temporary.appending(path: "Library")
        let first = temporary.appending(path: "First.pdf")
        let second = temporary.appending(path: "Second.pdf")
        let duplicate = temporary.appending(path: "Duplicate.pdf")
        try makePDF(first, pages: 2)
        try makePDF(second, pages: 3)
        try FileManager.default.copyItem(at: first, to: duplicate)

        let library = ReaderLibrary(root: home)
        let one = try await library.importBook(from: first)
        let two = try await library.importBook(from: second)
        let copy = try await library.importBook(from: duplicate)
        precondition(one.id == copy.id && one.id != two.id)
        checkReaderTabs(first: one, second: two)
        checkPDFNavigation()
        try await checkPDFRestoreAcrossFocusChanges(source: second)
        try await checkPDFSearchRegionNavigation(in: temporary)
        try checkPDFTranslation(in: temporary)
        try checkPDFChineseWords(in: temporary)
        try checkPDFTaggedTranslation(in: temporary)
        try checkPDFSpeech(in: temporary)
        try await checkWebNarration(in: temporary)
        try checkPDFActionPolicy(source: first)
        try await checkPDFFormProtection(root: temporary.appending(path: "PDF Form Protection"))
        try await checkPDFButtonRoundTrip(root: temporary.appending(path: "PDF Form Appearances"))
        try await checkPDFLibraryMerge(root: temporary.appending(path: "Merged PDFs"))
        checkCloudRetryDelay()
        ReaderPageCurlMeshTests.main()
        try await checkClosedBookGeneration(root: temporary.appending(path: "Generations"), first: first, second: second)
        try await checkLegacyCloudAssetQueue(root: temporary.appending(path: "Legacy Assets"), first: first, second: second)
        try await checkSearchIndex(root: temporary.appending(path: "Search"))
        try await checkNativeSearchCancellation(in: temporary)
        try await checkPersonalNotes(in: temporary)
        try await checkStableNoteLinks(in: temporary)
        try await checkWikiLinkCompletion(in: temporary)
        try await checkNoteLinks(in: temporary)
        try await checkNoteGraph(in: temporary)
        try await checkNoteLinkPreviews(in: temporary)
        try await checkNoteEmbeds(in: temporary)
        try await checkPDFRecognitionCache(root: temporary.appending(path: "PDF Recognition"), source: first)
        try checkPDFRecognitionRaster(source: first)
        try await checkPrivatePDFRecognition(root: temporary.appending(path: "Private PDF OCR"))
        try await checkMixedPDFRecognition(root: temporary.appending(path: "Mixed PDF OCR"))
        try await checkLibraryBackup(root: temporary.appending(path: "Backups"), first: first, second: second)
        try await checkBackupAfterPermanentDeletion(root: temporary.appending(path: "Closed Backup"), first: first, second: second)
        try await checkPDFEditRecovery(root: temporary.appending(path: "PDF Edit Recovery"), first: first, second: second)
        try await checkNativeAnnotationImport(in: temporary)
        try await checkPDFAnnotationSnapshots(in: temporary, original: first)
        try await checkCloudCatalogCheckpoints(in: temporary)
        try await checkCatalogCrashRecovery(in: temporary)
        try await checkReadingPositionWriter(root: temporary.appending(path: "Positions"))
        try await checkSynchronizedReadingPositions(root: temporary.appending(path: "Position Sync"), source: first)
        try await checkManualReadingStatusSync(root: temporary.appending(path: "Status Sync"), source: first)
        try await checkConcurrentCollectionMoves(root: temporary.appending(path: "Collection Sync"))
        try await checkOfflineReadingTracksSelectedRevision(in: temporary.appending(path: "Offline Revision Download"))
        try await checkWebAppearance(in: temporary.appending(path: "Book Appearance"))
        let original = try Data(contentsOf: first)
        let stored = try await library.file(for: one)
        let managedCopy = try Data(contentsOf: stored)
        precondition(managedCopy == original)
        try await checkImportIOErrors(root: temporary.appending(path: "Import Errors"), source: first)
        try await checkCoordinatedImport(root: temporary.appending(path: "Coordinated Import"), source: first)
        try await checkPublicationImport(in: temporary.appending(path: "Publication Imports"))
        #if READER_LIBRARY_TESTS
        try await checkSQLiteFullRecovery(root: temporary.appending(path: "SQLite Full Library"))
        #endif

        let collection = try await library.addCollection(name: "Research")
        try await library.addBooks([one.id, two.id, one.id], to: collection.id)
        try await library.moveBook(two.id, to: .before(one.id), in: collection.id)
        try await library.renameCollection(collection, name: "Field Work")

        let location = ReaderLocation(pageIndex: 1, progression: 0.5)
        try await library.setStatus(.wantToRead, for: one.id)
        try await library.savePosition(location, for: one.id, reachedEnd: false)
        try await library.addBookmark(ReaderBookmark(bookID: one.id, location: location, title: "Page 2"))
        let mark = ReaderPDFMark(bookID: one.id, pageIndex: 1, bounds: CGRect(x: 20, y: 20, width: 40, height: 9),
                                 kind: .highlight, contents: "Example")
        try await library.addPDFMarks([mark])
        try await library.setRemoved(true, for: two.id)

        let reopened = ReaderLibrary(root: home)
        let state = try await reopened.snapshot()
        precondition(state.books.count == 2)
        precondition(state.localBooks == [one.id, two.id])
        precondition(state.collections.map(\.name) == ["Field Work"])
        precondition(state.entries.sorted { $0.order < $1.order }.map(\.bookID) == [two.id, one.id])
        precondition(state.books.first { $0.id == one.id }?.status == .reading)
        precondition(state.books.first { $0.id == one.id }?.location == location)
        precondition(state.books.first { $0.id == two.id }?.removedAt != nil)
        precondition(state.bookmarks.first?.location == location)
        let persistedMarks = try await reopened.pdfMarks(for: one.id)
        precondition(persistedMarks == [mark])
        try await reopened.deletePDFMark(mark.id)
        let marksAfterDeletion = try await reopened.pdfMarks(for: one.id)
        precondition(marksAfterDeletion.isEmpty)
        try await reopened.setRemoved(false, for: two.id)
        try await reopened.setRemoved(true, for: [one.id, two.id])
        let trash = try await reopened.snapshot()
        precondition(trash.books.count == 2 && trash.books.allSatisfy { $0.removedAt != nil })
        try await reopened.setRemoved(false, for: [one.id, two.id])
        try await reopened.removeBooks([one.id, two.id], from: collection.id)
        let emptied = try await reopened.snapshot()
        precondition(emptied.entries.isEmpty && emptied.books.count == 2)
        try await reopened.deleteCollection(collection.id)
        let restored = try await reopened.snapshot()
        precondition(restored.books.count == 2 && restored.books.allSatisfy { $0.removedAt == nil })
        precondition(restored.collections.isEmpty && restored.entries.isEmpty)

        let invalid = temporary.appending(path: "Bad.epub")
        try Data([0x50, 0x4b, 0x03, 0x04, 0, 0]).write(to: invalid)
        do {
            _ = try await reopened.importBook(from: invalid)
            preconditionFailure("Malformed EPUB was accepted")
        } catch ReaderFailure.invalidFormat {
            let snapshot = try await reopened.snapshot()
            precondition(snapshot.books.count == 2)
        }
        try checkSyncJournal(temporary.appending(path: "sync.sqlite"))
        try checkCloudMerge(temporary.appending(path: "merge.sqlite"), book: one, other: two, collection: collection)
        try await checkEbookMarkConflicts(temporary.appending(path: "Ebook Annotation Conflicts"))
        try checkReadingPositionCompatibility(temporary.appending(path: "position-locator.sqlite"), id: one.id)
        try checkTextAnchorCompatibility(temporary.appending(path: "locator.sqlite"), book: one)
        try await checkCloudDownload(temporary.appending(path: "PeerLibrary"), source: first,
                                     mismatched: second, book: one)
        try await checkOpeningRefresh(temporary.appending(path: "Opening Refresh"))
        try await checkCatalogBeforeOriginalUpload(in: temporary.appending(path: "Catalog Before Assets"), source: first)
        try await checkPDFRevisions(reopened, book: one, original: first, inserting: second, in: temporary)
        try await checkEditedPDFDestinations(in: temporary.appending(path: "PDF Navigation Edits"), host: first)
        try await checkPDFThumbnailReorder(in: temporary.appending(path: "PDF Thumbnail Reorder"))
        try await checkPDFAnnotations(reopened, book: two, original: second)
        try await checkPrinting(original: second, book: two, in: temporary)
        try checkSearchablePDF(second)
        print("Reader library, deletion generations, search, backup, CloudKit journal and PDF checks passed")
    }

    private static func checkClosedBookGeneration(root: URL, first: URL, second: URL) async throws {
        let primaryRoot = root.appending(path: "Primary")
        let peerRoot = root.appending(path: "Peer")
        let primary = ReaderLibrary(root: primaryRoot)
        let peer = ReaderLibrary(root: peerRoot)
        let original = try await primary.importBook(from: first)
        let other = try await primary.importBook(from: second)
        let originalURL = try await primary.file(for: original)
        var readingLease: ReaderReadingLease? = try await primary.acquireReadingLease(for: original.generation)
        precondition(readingLease != nil)
        let ordered = [original, other].sorted { $0.generation.key < $1.generation.key }
        try await primary.setRemoved(true, for: ordered[0].id)
        do {
            try await primary.closeDeletedBooks(Set(ordered.map(\.generation)))
            preconditionFailure("A bulk delete accepted a book outside Recently Deleted")
        } catch ReaderFailure.missingBook {}
        let afterRejectedBatch = try await primary.snapshot()
        precondition(afterRejectedBatch.books.count == 2)
        precondition(afterRejectedBatch.books.first { $0.id == ordered[0].id }?.removedAt != nil)
        try await primary.setRemoved(false, for: ordered[0].id)
        let pages = ReaderPDFAnchor.originalPages(count: 3)
        let oldRevision = try await primary.savePDFRevision(from: second, bookID: original.id,
                                                           expectedParent: nil, pages: pages)
        let retainedRevision = try await primary.savePDFRevision(from: second, bookID: other.id,
                                                                expectedParent: nil, pages: pages)
        precondition(oldRevision.file == retainedRevision.file)
        let sharedFile = try await primary.file(for: retainedRevision)
        let sharedFingerprint = retainedRevision.file.fingerprint
        let sharedText = ReaderPDFRecognizedLine(pageID: pages[0], text: "Recognition for a shared PDF file",
                                                 bounds: CGRect(x: 12, y: 18, width: 150, height: 14))
        _ = try await primary.savePDFRecognitionPage([sharedText], pageID: pages[0], fingerprint: sharedFingerprint,
                                                      for: original.generation)
        let collection = try await primary.addCollection(name: "Retained collection")
        try await primary.addBooks([original.id, other.id], to: collection.id)
        let index = ReaderSearchDocument(bookID: original.id, fingerprint: original.id, format: .pdf)
        try await primary.indexSearchUnit(0, passages: ["old generation"], in: index)
        let baseline = try await primary.pendingCloudChanges()
        try await peer.stageCloudChanges(baseline.map { ReaderRemoteRecord(change: $0, systemFields: Data([1])) })
        _ = try await peer.advanceCloudCheckpoint("test", to: Data([1]))
        let mark = ReaderPDFMark(bookID: original.id, pageIndex: 0, pageID: "original-0",
                                 bounds: CGRect(x: 10, y: 20, width: 25, height: 30),
                                 kind: .note, contents: "Offline note")
        let editedOnlyPage = UUID().uuidString
        let orphan = ReaderPDFMark(bookID: original.id, pageIndex: 1, pageID: editedOnlyPage,
                                  bounds: CGRect(x: 8, y: 12, width: 25, height: 30),
                                  kind: .note, contents: "Note from an inserted page")
        try await peer.addPDFMarks([mark, orphan])
        let queued = try await peer.pendingCloudChanges()
        precondition(Set(queued.map(\.id)) == [mark.id, orphan.id])

        do {
            try await primary.closeDeletedBook(original.generation)
            preconditionFailure("An active book was closed without entering Recently Deleted")
        } catch ReaderFailure.missingBook {}
        try await primary.setRemoved(true, for: original.id)
        let trashed = try await primary.snapshot().books.first { $0.id == original.id }!
        var restored = trashed
        restored.removedAt = nil
        var edited = trashed
        edited.title = "A separate metadata edit"
        let restoredChange = try remote(restored, kind: .book, id: restored.id, version: "restore").change
        let editedChange = try remote(edited, kind: .book, id: edited.id, version: "metadata").change
        let result = try ReaderCloudMerge.merge(local: restoredChange, remote: editedChange,
                                                base: JSONEncoder().encode(trashed))
        let merged = try JSONDecoder().decode(ReaderBook.self, from: result.payload!)
        precondition(merged.removedAt == nil && merged.title == edited.title)
        try await primary.setRemoved(false, for: original.id)
        let live = try await primary.snapshot().books.first { $0.id == original.id }!
        precondition(live.removedAt == nil && live.generation == original.generation)
        try await primary.setRemoved(true, for: original.id)
        try await primary.closeDeletedBook(original.generation)
        let remaining = try await primary.pendingCloudChanges()
        let closure = remaining.first!
        precondition(closure.kind == .bookClosure)
        let beforeAcknowledgment = try await primary.pendingCloudAssetCleanup()
        precondition(beforeAcknowledgment.isEmpty)
        _ = try await primary.prepareCloudUpload(for: closure)
        try await primary.acknowledgeCloudChange(closure, systemFields: Data([4]))
        let closedForCleanup = try await primary.pendingCloudAssetCleanup()
        precondition(closedForCleanup == [original.generation])
        precondition(!remaining.contains { $0.kind == .book && $0.id == original.id })
        let lostIndex = try await primary.indexedSearchUnits(for: index)
        precondition(lostIndex.isEmpty)
        do {
            try await primary.indexSearchUnit(1, passages: ["late indexing result"], in: index)
            preconditionFailure("A closed generation accepted new search passages")
        } catch ReaderFailure.missingBook {}

        let replacement = try await primary.importBook(from: first)
        let replacementURL = try await primary.file(for: replacement)
        precondition(replacement.id == original.id && replacement.generation.number == 1 && replacementURL != originalURL)
        let replacementChange = try await primary.pendingCloudChanges().first {
            $0.kind == .book && $0.id == original.id
        }!
        let recordKey = try replacementChange.catalogRecordKey()
        precondition(recordKey == replacement.generation.key)
        let late = baseline + queued
        try await peer.stageCloudChanges(([replacementChange, closure] + late).map {
            ReaderRemoteRecord(change: $0, systemFields: Data([2]))
        })
        _ = try await peer.advanceCloudCheckpoint("test", to: Data([2]))
        let peerCleanup = try await peer.pendingCloudAssetCleanup()
        precondition(peerCleanup == [original.generation])
        try await peer.finishCloudAssetCleanup(original.generation)
        try await peer.stageCloudChanges([.init(change: closure, systemFields: Data([2]))])
        _ = try await peer.advanceCloudCheckpoint("test", to: Data([3]))
        let completedCleanup = try await peer.pendingCloudAssetCleanup()
        precondition(completedCleanup.isEmpty)
        let peerState = try await peer.snapshot()
        precondition(peerState.books.first { $0.id == original.id }?.generation == replacement.generation)
        precondition(peerState.entries.map(\.bookID) == [other.id])
        let peerMarks = try await peer.pdfMarks(for: original.id)
        let peerRevisions = try await peer.pdfRevisions(for: original.id)
        let peerUpload = try await peer.cloudUpload(for: queued[0])
        precondition(peerMarks.isEmpty && peerRevisions.isEmpty && peerUpload == nil)
        let reopenedDatabase = try ReaderDatabase(url: peerRoot.appending(path: "Library.sqlite"))
        let recovery = try reopenedDatabase.recoveredMarks()
        precondition(recovery.count == 2 && recovery.allSatisfy { $0.scope == original.generation })
        let savedMark = recovery.first { $0.id == mark.id }!
        let recovered = try JSONDecoder().decode(ReaderPDFMark.self, from: savedMark.payload)
        precondition(recovered == mark)
        let recoveryNotes = try await peer.recoveredNotes()
        let note = recoveryNotes.first { $0.recordID == mark.id }!
        let unableToRestore = recoveryNotes.first { $0.recordID == orphan.id }!
        precondition(note.bookTitle == original.title && note.note == mark.contents)
        _ = try await peer.installCloudFile(first, for: replacement)
        do {
            try await peer.restoreRecoveredNote(unableToRestore, into: replacement.generation)
            preconditionFailure("A note was restored to a page which does not exist")
        } catch ReaderFailure.recoveredNoteLocationUnavailable {}
        try await peer.restoreRecoveredNote(note, into: replacement.generation)
        let restoredNotes = try await peer.pdfMarks(for: original.id)
        let stillRecoverable = try await peer.recoveredNotes()
        precondition(restoredNotes.count == 1 && restoredNotes[0].libraryGeneration == 1)
        precondition(restoredNotes[0].contents == mark.contents && restoredNotes[0].id != mark.id)
        precondition(stillRecoverable.map(\.recordID) == [orphan.id])

        let reopened = ReaderLibrary(root: primaryRoot)
        try await reopened.drainClosedFileCleanup()
        precondition(FileManager.default.fileExists(atPath: originalURL.path))
        readingLease = nil
        try await reopened.drainClosedFileCleanup()
        precondition(!FileManager.default.fileExists(atPath: originalURL.path))
        precondition(FileManager.default.fileExists(atPath: replacementURL.path))
        precondition(FileManager.default.fileExists(atPath: sharedFile.path))
        let retainedRecognition = try await reopened.cachedPDFRecognition(sharedFingerprint)
        precondition(retainedRecognition[pages[0]] == [sharedText])
        try await reopened.setRemoved(true, for: other.id)
        try await reopened.closeDeletedBook(other.generation)
        try await reopened.drainClosedFileCleanup()
        precondition(!FileManager.default.fileExists(atPath: sharedFile.path))
        let erasedRecognition = try await reopened.cachedPDFRecognition(sharedFingerprint)
        precondition(erasedRecognition.isEmpty)
    }

    private static func checkPDFRecognitionCache(root: URL, source: URL) async throws {
        let library = ReaderLibrary(root: root)
        let book = try await library.importBook(from: source)
        let pages = ReaderPDFAnchor.originalPages(count: 2)
        let first = ReaderPDFRecognizedLine(pageID: pages[0], text: "Previous line",
                                            bounds: CGRect(x: 20, y: 30, width: 60, height: 10))
        let second = ReaderPDFRecognizedLine(pageID: pages[1], text: "Previous page two", bounds: first.bounds)
        let legacyDirectory = root.appending(path: "PDF Recognition")
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        let legacyFile = legacyDirectory.appending(path: "\(book.id).json")
        let legacyData = try JSONEncoder().encode([first, second])
        try legacyData.write(to: legacyFile)
        let legacy = try await library.cachedPDFRecognition(book.id)
        precondition(legacy == [pages[0]: [first], pages[1]: [second]])

        let added = ReaderPDFRecognizedLine(pageID: pages[0], text: "New line",
                                            bounds: first.bounds.offsetBy(dx: 0, dy: 20))
        let other = ReaderPDFRecognizedLine(pageID: pages[0], text: "Additional region",
                                            bounds: first.bounds.offsetBy(dx: 0, dy: 40))
        let repeated = ReaderPDFRecognizedLine(pageID: pages[0], text: "previous LINE", bounds: first.bounds)
        let peer = ReaderLibrary(root: root)
        async let firstWrite = library.savePDFRecognitionPage(
            [repeated, added], pageID: pages[0], fingerprint: book.id, for: book.generation)
        async let secondWrite = peer.savePDFRecognitionPage(
            [other], pageID: pages[0], fingerprint: book.id, for: book.generation)
        _ = try await (firstWrite, secondWrite)
        let reopened = ReaderLibrary(root: root)
        let recognized = try await reopened.cachedPDFRecognition(book.id)
        precondition(Set(recognized[pages[0]]?.map(\.id) ?? []) == [first.id, added.id, other.id])
        precondition(recognized[pages[1]] == [second])
        let unchangedLegacy = try Data(contentsOf: legacyFile)
        precondition(unchangedLegacy == legacyData)

        let standard = ReaderPDFRecognition.profile(for: [])
        let english = ReaderPDFRecognition.profile(for: ["en-US", "en-US", "unknown"])
        precondition(english.languages == ["en-US"])
        let reversed = ReaderPDFRecognition.profile(for: standard.languages.reversed())
        precondition(standard.languages == ["zh-Hans", "en-US"] && reversed != standard)
        func key(_ profile: ReaderPDFRecognitionProfile, _ region: CGRect? = nil) -> ReaderPDFRecognitionCacheKey {
            .init(fingerprint: book.id, target: .init(pageID: pages[0], index: 0, region: region), profile: profile)
        }
        let region = CGRect(x: 30, y: 41, width: 70, height: 80)
        let scoped = ReaderPDFRecognizedLine(pageID: pages[0], text: "English result", bounds: region, confidence: 0.91)
        let legacyDisplay = try await reopened.cachedPDFRecognition(book.id, profile: standard)
        precondition(legacyDisplay == recognized)
        let legacyHit = try await reopened.cachedPDFRecognitionResult(key(standard), for: book.generation)
        precondition(legacyHit == nil)
        _ = try await library.savePDFRecognitionResult([scoped], key: key(english, region), for: book.generation)
        _ = try await library.savePDFRecognitionResult([], key: key(english), for: book.generation)
        _ = try await library.savePDFRecognitionResult([added], key: key(standard, region), for: book.generation)
        let nextRevision = ReaderPDFRecognitionProfile(languages: english.languages, revision: english.revision + 1)
        for miss in [key(reversed, region), key(nextRevision, region), key(english, region.offsetBy(dx: 1, dy: 0))] {
            let hit = try await reopened.cachedPDFRecognitionResult(miss, for: book.generation)
            precondition(hit == nil)
        }
        let exactRegion = try await reopened.cachedPDFRecognitionResult(key(english, region), for: book.generation)
        let emptyPage = try await reopened.cachedPDFRecognitionResult(key(english), for: book.generation)
        let englishDisplay = try await reopened.cachedPDFRecognition(book.id, profile: english)
        precondition(exactRegion == [scoped] && emptyPage == [] && englishDisplay == [pages[0]: [scoped]])

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await library.savePDFRecognitionPage([repeated], pageID: pages[0],
                                                             fingerprint: book.id, for: book.generation)
        }
        do {
            _ = try await cancelled.value
            preconditionFailure("A cancelled OCR page was accepted")
        } catch is CancellationError {}
        let afterCancellation = try await reopened.cachedPDFRecognition(book.id)
        precondition(afterCancellation == recognized)

        try await reopened.setRemoved(true, for: book.id)
        try await reopened.closeDeletedBook(book.generation)
        try await reopened.drainClosedFileCleanup()
        let deleted = try await reopened.cachedPDFRecognition(book.id)
        let deletedScoped = try await reopened.cachedPDFRecognition(book.id, profile: english)
        precondition(deletedScoped.isEmpty && deleted.isEmpty && !FileManager.default.fileExists(atPath: legacyFile.path))
        do {
            _ = try await library.savePDFRecognitionPage([added], pageID: pages[0], fingerprint: book.id,
                                                          for: book.generation)
            preconditionFailure("A closed book accepted a late OCR page")
        } catch ReaderFailure.missingBook {}
    }

    private static func checkPrivatePDFRecognition(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let phrase = "Private sample"
        let password = "fixture-reader"
        guard let bitmap = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            preconditionFailure("Could not allocate OCR fixture")
        }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
        let font = CTFontCreateWithName("Helvetica" as CFString, 64, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: phrase, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
        ]))
        bitmap.textPosition = CGPoint(x: 80, y: 180)
        CTLineDraw(line, bitmap)
        let chineseLine = CTLineCreateWithAttributedString(NSAttributedString(string: "阅读书库", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("PingFangSC-Regular" as CFString, 64, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
        ]))
        bitmap.textPosition = CGPoint(x: 80, y: 80)
        CTLineDraw(chineseLine, bitmap)
        guard let image = bitmap.makeImage() else { preconditionFailure("Could not render OCR fixture") }

        func fixture(_ name: String, permissions: CGPDFAccessPermissions?) -> URL {
            let url = root.appending(path: name + ".pdf")
            var box = CGRect(x: 0, y: 0, width: 400, height: 200)
            let attributes: CFDictionary? = permissions.map { permissions in
                [kCGPDFContextOwnerPassword: "fixture-owner", kCGPDFContextUserPassword: password,
                 kCGPDFContextAccessPermissions: permissions.rawValue] as CFDictionary
            }
            guard let pdf = CGContext(url as CFURL, mediaBox: &box, attributes) else {
                preconditionFailure("Could not create OCR fixture")
            }
            pdf.beginPDFPage(nil)
            pdf.draw(image, in: box)
            pdf.endPDFPage()
            pdf.closePDF()
            return url
        }

        let readable = fixture("Allowed", permissions: .allowsContentCopying)
        let denied = fixture("Restricted", permissions: [])
        let library = ReaderLibrary(root: root.appending(path: "Library"))
        let book = try await library.importBook(from: readable)
        let original = try await library.file(for: book)
        let encryptedBytes = try Data(contentsOf: original)
        let pageID = ReaderPDFAnchor.originalPages(count: 1)[0]
        let target = ReaderPDFRecognitionTarget(pageID: pageID, index: 0, region: nil)
        let session = try ReaderPDFSessionRecognition(source: original, password: password)
        let result = try await session.recognize(target: target, languages: ["en-US"])
        precondition(result.contains {
            ReaderSearchText.normalize($0.text).contains(ReaderSearchText.normalize(phrase)) && $0.pageID == pageID
                && $0.confidence.map { (0...1).contains($0) } == true
        })

        let bilingual = try await session.recognize(target: target, profile: ReaderPDFRecognition.profile(for: []))
        precondition(bilingual.contains { $0.text.filter { !$0.isWhitespace }.contains("阅读书库") })
        let bilingualHits = try await ReaderPDFOCRSearchResult.find(phrase, on: [
            .init(id: pageID, rotation: 0, bounds: CGRect(x: 0, y: 0, width: 400, height: 200), lines: bilingual),
        ])
        precondition(!bilingualHits.isEmpty)

        for (url, attempt) in [(original, "incorrect"), (denied, password)] {
            do {
                _ = try ReaderPDFSessionRecognition(source: url, password: attempt)
                preconditionFailure("Private OCR ignored the PDF password or copy permission")
            } catch ReaderFailure.unsupportedPDFEdit {}
        }
        do {
            _ = try ReaderPDFRecognition.recognize(source: original, target: target, languages: ["en-US"])
            preconditionFailure("An encrypted PDF entered the persistent OCR path")
        } catch ReaderFailure.unsupportedPDFEdit {}
        let afterOCR = try Data(contentsOf: original)
        let cached = try await library.cachedPDFRecognition(book.id)
        precondition(afterOCR == encryptedBytes && cached.isEmpty)

        let scan = try await library.importBook(from: fixture("Searchable OCR evidence", permissions: nil))
        let scanFile = try await library.file(for: scan)
        let profile = ReaderPDFRecognition.profile(for: ["en-US"])
        let recognized = try ReaderPDFRecognition.recognize(source: scanFile, target: target, profile: profile)
        _ = try await library.savePDFRecognitionResult(recognized, key: .init(fingerprint: scan.id, target: target, profile: profile),
                                                       for: scan.generation)
        let reopenedCache = try await library.cachedPDFRecognition(scan.id, profile: profile)
        let chinese = try ReaderPDFRecognition.recognize(source: scanFile, target: target, profile: ReaderPDFRecognition.profile(for: []))
        let scanBytes = try Data(contentsOf: scanFile)
        let scanPage = PDFDocument(data: scanBytes)!
        precondition(scanPage.page(at: 0)?.numberOfCharacters == 0)
        let scanLine = chinese.first { $0.text.contains("书库") }!
        let sourceTerm = (scanLine.text as NSString).range(of: "书库")
        let glyphs = scanLine.glyphs!.filter { NSIntersectionRange(NSRange($0.range), sourceTerm).length > 0 }
        precondition(glyphs.count == 2)
        for glyph in glyphs {
            let point = CGPoint(x: glyph.bounds.midX, y: glyph.bounds.midY)
            let selected = ReaderPDFOCRWordSelection.word(at: point, in: chinese, rotation: 0)
            precondition(selected?.text == "书库" && selected?.startOffset == sourceTerm.location)
            precondition(selected?.regions == [glyphs.reduce(CGRect.null) { $0.union($1.bounds) }])
            let pressedWord = ReaderPDFOCRSelection(word: selected!, page: 0)
            precondition(pressedWord.start.offset == sourceTerm.location && pressedWord.end.offset == NSMaxRange(sourceTerm))
            precondition(pressedWord.wordHit == .init(page: 0, line: scanLine.id, offset: glyph.range.lowerBound))
        }
        let scanHits = try await ReaderPDFOCRSearchResult.find("书库", on: [
            .init(id: pageID, rotation: 0, bounds: scanPage.page(at: 0)!.bounds(for: .cropBox), lines: chinese),
        ])
        precondition(scanHits.first?.hasExactRegions == true
                     && scanHits.first?.regions == [glyphs.reduce(CGRect.null) { $0.union($1.bounds) }])
        var legacy = scanLine
        legacy.id = UUID()
        legacy.glyphs = nil
        let upgraded = ReaderPDFRecognition.merge([legacy], adding: [scanLine])
        precondition(upgraded.count == 1 && upgraded.first?.id == legacy.id && upgraded.first?.glyphs == scanLine.glyphs)
        let defaultProfile = ReaderPDFRecognition.profile(for: [])
        let legacyKey = ReaderPDFRecognitionCacheKey(fingerprint: scan.id, target: target, profile: defaultProfile)
        let existing = try await library.savePDFRecognitionResult([legacy], key: legacyKey, for: scan.generation)
        precondition(existing == [legacy])
        let liveUpgrade = try await library.savePDFRecognitionResult(chinese, key: legacyKey, for: scan.generation)
        let persistedUpgrade = try await library.cachedPDFRecognitionResult(legacyKey, for: scan.generation)
        precondition(liveUpgrade == upgraded && persistedUpgrade == upgraded)
        let reused = try JSONDecoder().decode(ReaderPDFRecognizedLine.self, from: JSONEncoder().encode(scanLine))
        precondition(reused == scanLine)
        let searchable = try ReaderPDFTextLayer.write(into: scanBytes, lines: [0: chinese])
        let searchablePDF = PDFDocument(data: searchable)!
        let searchablePage = searchablePDF.page(at: 0)!
        let chineseSource = searchablePage.string! as NSString
        let term = chineseSource.range(of: "书库")
        precondition(term.location != NSNotFound, "OCR fixture returned \(chineseSource)")
        let glyph = searchablePage.selection(for: NSRange(location: term.location + 1, length: 1))!.bounds(for: searchablePage)
        let word = ReaderPDFWordSelection.chineseWord(at: CGPoint(x: glyph.midX, y: glyph.midY), on: searchablePage)
        precondition(word?.text == "书库", "Word selection in exported OCR text layer")
        let unchangedScan = try Data(contentsOf: scanFile)
        precondition(unchangedScan == scanBytes)
        print("OCR Chinese word selection retained Vision glyph ranges on the unchanged original scan and in the searchable export")
        try await checkPDFOCRRanges()
        let originalIDs = [pageID]
        let loader = ReaderPDFSearchPages(file: scanFile)
        let recognizedPassages = try await loader.recognizedPassages(reopenedCache, pageIDs: originalIDs)
        let pdfCorpus = ReaderSearchDocument(bookID: scan.id, fingerprint: scan.id, format: .pdf)
        try await library.indexSearchUnit(0, passages: loader.passages(on: 0), in: pdfCorpus)
        let withoutOCR = try await ReaderAIBookSearch.hits(for: phrase, in: pdfCorpus, library: library)
        let withOCR = try await ReaderAIBookSearch.hits(for: phrase, in: pdfCorpus, library: library,
                                                      recognizedPDFText: recognizedPassages.mapValues { $0.map(\.text) })
        precondition(withoutOCR.isEmpty && withOCR.first?.unit == 0)
        guard let hit = withOCR.first, hit.passage > 0, let pdf = PDFDocument(url: scanFile),
              let ocr = recognizedPassages[0]?[hit.passage - 1],
              let passage = ReaderAIPDFCitation.recognizedText([ocr], in: pdf, index: 0, fingerprint: scan.id, pageIDs: originalIDs),
              let citation = passage.citation else { preconditionFailure("Scanned search hit did not produce an OCR citation") }
        precondition(passage.text.localizedCaseInsensitiveContains(phrase) && citation.label.contains("OCR"))
        let question = ReaderAIQuestion(source: .init(title: "Scan", format: "PDF"), question: "What does the scan say?",
                                        selection: nil, history: [], bookPassages: [passage])!
        precondition(question.messages[0].content.contains("recognized from scanned page images"))
        let review = ReaderAICitationReview(document: .init("The scan reads “\(phrase)” [[S1]]."), passages: [passage])
        precondition(review.verifiedReferences.first?.target == citation)
        let record = try JSONDecoder().decode(ReaderAICitationTarget.self, from: JSONEncoder().encode(citation))
        let cleanViewer = PDFDocument(url: scanFile)!
        let resolved = ReaderAIPDFCitation.resolveOCR(record, in: cleanViewer, fingerprint: scan.id, pageIDs: originalIDs)
        precondition(resolved?.count == 1 && resolved?.first?.page === cleanViewer.page(at: 0)
                     && resolved?.first?.regions == ocr.regions)
        let summaryCache = try await library.pdfRecognitionForSummary(scan.id, profile: profile)
        let complete = try await loader.summaryContents(on: 0, fingerprint: scan.id, pageIDs: originalIDs,
                                                         recognized: summaryCache.pages[pageID] ?? [],
                                                         completedOCR: summaryCache.completed.contains(pageID))
        let partial = try await loader.summaryContents(on: 0, fingerprint: scan.id, pageIDs: originalIDs,
                                                        recognized: summaryCache.pages[pageID] ?? [], completedOCR: false)
        let unavailable = try await loader.summaryContents(on: 0, fingerprint: scan.id, pageIDs: originalIDs,
                                                            recognized: [], completedOCR: false)
        precondition(complete.coverage == .complete && complete.passages.contains(passage))
        precondition(partial.coverage == .partial && unavailable.coverage == .missing)
        precondition(ReaderAIPDFCitation.resolveOCR(record, in: cleanViewer, fingerprint: book.id, pageIDs: originalIDs) == nil)
        precondition(ReaderAIPDFCitation.resolveOCR(record, in: cleanViewer, fingerprint: scan.id, pageIDs: ["original:2"]) == nil)
        let invalid = ReaderAICitationTarget(label: "OCR", anchor: .pdfOCR(fingerprint: scan.id, pageID: pageID,
                                           regions: [CGRect(x: -200, y: -200, width: 5, height: 5)]), text: passage.text)
        precondition(ReaderAIPDFCitation.resolveOCR(invalid, in: cleanViewer, fingerprint: scan.id, pageIDs: originalIDs) == nil)
        do {
            _ = try await ReaderPDFSearchPages(file: original).recognizedPassages([pageID: result], pageIDs: originalIDs)
            preconditionFailure("AI book search accepted an encrypted OCR cache")
        } catch ReaderFailure.missingBook {}
        print("Reader AI OCR found scanned text and restored original page regions without another OCR run")
    }

    private static func checkPDFOCRRanges() async throws {
        func line(_ text: String, page: Int, x: CGFloat, y: CGFloat, width: CGFloat) -> ReaderPDFRecognizedLine {
            let bounds = CGRect(x: x, y: y, width: width, height: 11)
            var offset = 0
            let step = width / CGFloat(text.count)
            let glyphs = text.enumerated().compactMap { index, character -> ReaderPDFRecognizedLine.Glyph? in
                let next = offset + String(character).utf16.count
                defer { offset = next }
                guard !character.isWhitespace else { return nil }
                return .init(range: offset..<next, bounds: .init(x: x + CGFloat(index) * step, y: y,
                                                                width: step, height: bounds.height))
            }
            return .init(pageID: String(page), text: text, bounds: bounds, glyphs: glyphs)
        }
        let first = line("窗外春风", page: 0, x: 48, y: 625, width: 165)
        let last = line("船已到港。", page: 2, x: 68, y: 692, width: 105)
        let rows = [
            [line("先前正文。", page: 0, x: 48, y: 655, width: 165), first],
            [line("吹过", page: 1, x: 48, y: 692, width: 165),
             line("河岸。", page: 1, x: 48, y: 677, width: 70)],
            [last, line("下文无关。", page: 2, x: 48, y: 662, width: 165)],
        ]
        let crop = CGRect(x: 0, y: 0, width: 450, height: 800)
        let pages = Dictionary(uniqueKeysWithValues: rows.enumerated().map { index, body in
            let header = line("阅读试样", page: index, x: 48, y: 762, width: 75)
            let footer = line(String(index + 1), page: index, x: 210, y: 28, width: 10)
            return (index, ReaderPDFOCRSelection.Page(rotation: 0, bounds: crop,
                                                       lines: [footer] + body.reversed() + [header], complete: true))
        })
        let from = ReaderPDFOCRSelection.Endpoint(page: 0, line: first.id, offset: 2)
        let to = ReaderPDFOCRSelection.Endpoint(page: 2, line: last.id, offset: 4)
        let forward = ReaderPDFOCRSelection(from: from, to: to, pages: pages)
        let backward = ReaderPDFOCRSelection(from: to, to: from, pages: pages)
        precondition(forward?.text == "春风吹过河岸。\n船已到港", forward?.text ?? "Missing OCR range")
        precondition(forward?.text.utf8.elementsEqual(backward?.text.utf8 ?? "".utf8) == true)
        precondition(forward?.start == from && backward?.start == from && backward?.end == to)
        precondition(forward?.wordHit == nil && backward?.wordHit == nil)
        var sharedWordBox = line("Harbor", page: 0, x: 50, y: 500, width: 72)
        let wordBounds = sharedWordBox.bounds
        sharedWordBox.glyphs = sharedWordBox.glyphs?.map { .init(range: $0.range, bounds: wordBounds) }
        let sharedWord = ReaderPDFOCRWordSelection.word(at: CGPoint(x: 99, y: 505), in: [sharedWordBox], rotation: 0)!
        let sharedSelection = ReaderPDFOCRSelection(word: sharedWord, page: 0)
        precondition(sharedSelection.text == "Harbor" && sharedSelection.wordHit == nil && sharedSelection.start.offset == 0)
        let fragments = backward?.fragments ?? []
        precondition(fragments.map(\.page) == [0, 1, 2] && fragments.map { $0.regions.count } == [1, 2, 1])
        precondition(fragments[0].regions.first?.minX == first.glyphs?[2].bounds.minX)
        precondition(fragments[2].regions.first?.maxX == last.glyphs?[3].bounds.maxX)
        let missing = pages.filter { $0.key != 1 }
        precondition(ReaderPDFOCRSelection(from: from, to: to, pages: missing) == nil)
        var incomplete = pages
        incomplete[1] = .init(rotation: 0, bounds: crop, lines: rows[1], complete: false)
        precondition(ReaderPDFOCRSelection(from: from, to: to, pages: incomplete) == nil)

        let english1 = line("An English", page: 0, x: 48, y: 695, width: 94)
        let english2 = line("sentence g\u{0308}l.", page: 0, x: 48, y: 680, width: 99)
        let english3 = line("New paragraph.", page: 0, x: 68, y: 649, width: 121)
        let page = ReaderPDFOCRSelection.Page(rotation: 0, bounds: crop, lines: [english3, english1, english2], complete: true)
        let glyph = english1.glyphs![3]
        let hit = CGPoint(x: glyph.bounds.minX + glyph.bounds.width * 0.1, y: glyph.bounds.midY)
        let englishStart = page.endpoint(on: 0, at: hit, requiresGlyph: true)!
        let englishEnd = ReaderPDFOCRSelection.Endpoint(page: 0, line: english3.id, offset: 3)
        precondition(englishStart.line == english1.id && englishStart.offset == glyph.range.lowerBound)
        let english = ReaderPDFOCRSelection(from: englishStart, to: englishEnd, pages: [0: page])
        precondition(english?.text == "nglish sentence g\u{0308}l.\nNew", english?.text ?? "Missing English OCR range")
        let combining = ReaderPDFOCRSelection.Endpoint(page: 0, line: english2.id, offset: 10)
        precondition(ReaderPDFOCRSelection(from: englishStart, to: combining, pages: [0: page]) == nil)
        let leftTop = line("之前的文字。", page: 0, x: 48, y: 692, width: 140)
        let leftLast = line("晨雾散了。", page: 0, x: 48, y: 677, width: 140)
        let rightNext = line("后续正文。", page: 0, x: 235, y: 677, width: 140)
        let boundaries: [(CGFloat, String)] = [(0, ""), (22, "\n")]
        for (indent, separator) in boundaries {
            let rightFirst = line("船已靠岸。", page: 0, x: 235 + indent, y: 692, width: 118)
            let columns = ReaderPDFOCRSelection.Page(rotation: 0, bounds: crop,
                lines: [rightNext, leftTop, rightFirst, leftLast], complete: true)
            let end = ReaderPDFOCRSelection.Endpoint(page: 0, line: rightFirst.id, offset: 5)
            let start = ReaderPDFOCRSelection.Endpoint(page: 0, line: leftLast.id, offset: 0)
            let range = ReaderPDFOCRSelection(from: end, to: start, pages: [0: columns])
            precondition(range?.text == "晨雾散了。"+separator+"船已靠岸。", range?.text ?? "Missing selection across columns")
            precondition(range?.fragments.first?.regions.count == 2)
            let crossColumn = try await ReaderPDFOCRSearchResult.find("晨雾散了。船已靠岸", on: [
                .init(id: "0", rotation: 0, bounds: crop, lines: columns.lines),
            ])
            precondition(crossColumn.isEmpty)
        }
        print("PDF OCR ranges kept ordered endpoints, omitted running matter, and waited for complete pages")

        let searchPage = ReaderPDFOCRSearchResult.Page(id: "0", rotation: 0, bounds: crop, lines: page.lines)
        let folded = try await ReaderPDFOCRSearchResult.find("ENGLISH sentence gl", on: [searchPage])
        precondition(folded.count == 1 && folded[0].hit.match == "English sentence g\u{0308}l"
                     && folded[0].hasExactRegions
                     && folded[0].regions == [ReaderPDFOCRWordSelection.bounds(of: 3..<10, in: english1)!,
                                              ReaderPDFOCRWordSelection.bounds(of: 0..<12, in: english2)!])
        let acrossParagraphs = try await ReaderPDFOCRSearchResult.find("gl. New", on: [searchPage])
        precondition(acrossParagraphs.isEmpty)
        let han = try await ReaderPDFOCRSearchResult.find("吹过河", on: [
            .init(id: "1", rotation: 0, bounds: crop, lines: rows[1]),
        ])
        precondition(han.count == 1 && han[0].hasExactRegions
                     && han[0].regions == [rows[1][0].bounds, rows[1][1].glyphs![0].bounds])
        let wrapped = line("An inter\u{00AD}", page: 0, x: 48, y: 695, width: 92)
        let continuation = line("operable system", page: 0, x: 48, y: 680, width: 150)
        let softHyphen = try await ReaderPDFOCRSearchResult.find("interoperable", on: [
            .init(id: "0", rotation: 0, bounds: crop, lines: [continuation, wrapped]),
        ])
        precondition(softHyphen.count == 1 && softHyphen[0].hasExactRegions
                     && softHyphen[0].regions == [ReaderPDFOCRWordSelection.bounds(of: 3..<8, in: wrapped)!,
                                                  ReaderPDFOCRWordSelection.bounds(of: 0..<8, in: continuation)!])
        var legacy = english1
        legacy.glyphs = nil
        let fallback = try await ReaderPDFOCRSearchResult.find("English", on: [
            .init(id: "0", rotation: 0, bounds: crop, lines: [legacy]),
        ])
        precondition(fallback.count == 1 && !fallback[0].hasExactRegions && fallback[0].regions == [legacy.bounds])
        let repeated = line("English English", page: 0, x: 48, y: 600, width: 150)
        let repeatedPage = ReaderPDFOCRSearchResult.Page(id: "0", rotation: 0, bounds: crop, lines: [repeated])
        let occurrences = try await ReaderPDFOCRSearchResult.find("English", on: [repeatedPage])
        let limited = try await ReaderPDFOCRSearchResult.find("English", on: [repeatedPage], limit: 1)
        precondition(occurrences.count == 2 && occurrences[0].id != occurrences[1].id
                     && occurrences[0].regions[0].maxX < occurrences[1].regions[0].minX
                     && limited.map(\.id) == [occurrences[0].id])
        print("PDF OCR search matched wrapped English and Chinese ranges, respected layout boundaries, and mapped repeated hits separately")
    }

    private static func checkPDFRecognitionRaster(source: URL) throws {
        let crop = CGRect(x: 17, y: 23, width: 164, height: 210)
        let requested = CGRect(x: 3.5, y: 109.25, width: 45, height: 33.5)
        for rotation in [0, 90, 180, 270] {
            guard let fixture = PDFDocument(url: source), let page = fixture.page(at: 0) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            page.setBounds(crop, for: .cropBox)
            page.rotation = rotation
            guard let data = fixture.dataRepresentation(),
                  let native = PDFDocument(data: data)?.page(at: 0)?.pageRef else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            precondition(native.rotationAngle == rotation)
            let full = try ReaderPDFRecognition.rasterGeometry(native, region: nil)
            let selected = try ReaderPDFRecognition.rasterGeometry(native, region: requested)
            precondition(full.target == crop && selected.target == crop.intersection(requested))
            for geometry in [full, selected] {
                let projected = geometry.target.applying(geometry.pageToBitmap)
                precondition(geometry.clip.insetBy(dx: -0.001, dy: -0.001).contains(projected))
                precondition(projected.insetBy(dx: -0.001, dy: -0.001).contains(geometry.clip))
                precondition(geometry.pixels.insetBy(dx: -0.001, dy: -0.001).contains(geometry.clip))
                precondition(geometry.pixels.width - geometry.clip.width < 2.001)
                precondition(geometry.pixels.height - geometry.clip.height < 2.001)
            }
            let origin = selected.target.origin
            let bitmapPoint = origin.applying(selected.pageToBitmap)
            let returned = bitmapPoint.applying(selected.pageToBitmap.inverted())
            precondition(abs(origin.x - returned.x) < 0.001 && abs(origin.y - returned.y) < 0.001)
            precondition(selected.pixels.width * selected.pixels.height < full.pixels.width * full.pixels.height / 8)
            do {
                _ = try ReaderPDFRecognition.rasterGeometry(native, region: CGRect(x: 900, y: 900, width: 10, height: 10))
                preconditionFailure("OCR allocated a bitmap outside the page")
            } catch ReaderFailure.unsupportedPDFEdit {}
        }
    }

    @MainActor
    private static func checkNativeSearchCancellation(in root: URL) async throws {
        func chapter(_ text: String) -> String { "<html><body><p>\(text)</p></body></html>" }
        func waitFor(_ description: String, until ready: () -> Bool) async throws {
            for _ in 0..<200 where !ready() { try await Task.sleep(for: .milliseconds(5)) }
            precondition(ready(), description)
        }

        let file = try makeEPUB(in: root, name: "Cancel Search Jump", chapterMarkup: chapter("Original reading position."),
                                additionalChapters: [chapter("First live search result."), chapter("Second live search result.")])
        let library = ReaderLibrary(root: root.appending(path: "Cancel Search Library"))
        let book = try await library.importBook(from: file)
        let session = ReaderEPUBSession(library: library, readingLease: nil)
        var locations: [(ReaderLocation, Bool)] = []
        let size = CGSize(width: 420, height: 360)
        session.setViewport(size)
        await session.open(file: file, book: book, edition: nil, initialPosition: nil,
                           appearance: .init(columns: .single), location: { locations.append(($0, $2)) },
                           restored: nil, external: { _ in })
        defer { session.stop() }
        session.search("live search result")
        try await waitFor("The search index did not return both chapters") { !session.textIndex.isWorking }
        let hits = session.textIndex.matches
        precondition(hits.map(\.unit) == [1, 2] && session.layout?.chapter.spineIndex == 0)
        let originOffset = session.readingOffset
        let locationCount = locations.count

        session.openSearchHit(hits[0])
        try await waitFor("A search destination must mount before switching tabs") { session.layout?.chapter.spineIndex == 1 }
        let inactive = session.presentation
        session.deactivate()
        session.showReadingViewport(CGRect(origin: .zero, size: size), for: inactive)
        guard session.layout?.chapter.spineIndex == 0 && session.readingOffset == originOffset else {
            throw ReaderFailure.storage("Switching tabs kept an unconfirmed search result in the original tab.")
        }
        precondition(!session.searching && !session.canGoBack && locations.count == locationCount)

        let publication = try ReaderEPUBPackage(file: file)
        let chapterTwo = try publication.chapter(at: 2)
        let bookmark = ReaderEPUBAnchor.location(in: chapterTwo, range: 0..<0, revision: book.id,
                                                 spineID: publication.spine[2].resource.id, sectionCount: 3)!
        let jump = Task { await session.goToAnchor(bookmark, recordsReading: true) }
        try await waitFor("The bookmark destination was not mounted") { session.layout?.chapter.spineIndex == 2 }
        let beforeAppearance = session.presentation
        session.applyAppearance(.init(textSize: 145, columns: .single))
        session.showReadingViewport(CGRect(origin: .zero, size: size), for: beforeAppearance)
        let opened = await jump.value
        precondition(opened == nil && session.layout?.chapter.spineIndex == 0 && session.readingOffset == originOffset)
        precondition(session.layout?.configuration.appearance.textSize == 145)
        precondition(!session.canGoBack && locations.count == locationCount)

        session.openSearchHit(hits[0])
        try await waitFor("The first search result was not mounted") { session.layout?.chapter.spineIndex == 1 }
        precondition(session.searching && !session.textIndex.isWorking && !session.canGoBack)
        let abandoned = session.presentation
        session.cancelSearch()
        session.showReadingViewport(CGRect(origin: .zero, size: size), for: abandoned)
        try await waitFor("Cancel did not bring back the original chapter") { session.layout?.chapter.spineIndex == 0 }
        precondition(!session.searching && !session.canGoBack && session.selection == nil)
        precondition(session.readingOffset == originOffset && locations.count == locationCount)

        session.openSearchHit(hits[0])
        try await waitFor("The repeated result was not mounted") { session.layout?.chapter.spineIndex == 1 }
        let replaced = session.presentation
        session.openSearchHit(hits[1])
        try await waitFor("The replacement result was not mounted") { session.layout?.chapter.spineIndex == 2 }
        let viewport = CGRect(origin: .zero, size: size)
        session.showReadingViewport(viewport, for: replaced)
        precondition(session.searching && !session.canGoBack && locations.count == locationCount)
        session.showReadingViewport(viewport, for: session.presentation)
        try await waitFor("The replacement result did not finish") { !session.searching }
        precondition(session.canGoBack && session.selection != nil && locations.count == locationCount + 1)
        precondition(locations.last?.0.resource == "chapter-3.xhtml" && locations.last?.1 == true)

        session.navigate("back")
        try await waitFor("History did not restore the original chapter") { session.layout?.chapter.spineIndex == 0 }
        session.showReadingViewport(viewport, for: session.presentation)
        try await waitFor("The restored position did not enter the viewport") { locations.count > locationCount + 1 }
        precondition(session.canGoForward && session.readingOffset == originOffset && locations.count == locationCount + 2)
        print("Native ebook cancellation restored the search origin, ignored abandoned exposure, and recorded only the confirmed replacement")
    }

    @MainActor
    private static func checkSearchIndex(root: URL) async throws {
        let source = ReaderLibrary(root: root)
        let first = ReaderSearchDocument(bookID: "one", fingerprint: "original", format: .epub)
        let second = ReaderSearchDocument(bookID: "two", fingerprint: "original", format: .azw3)
        let revision = ReaderSearchDocument(bookID: "one", fingerprint: "revision", format: .epub)
        let text = "😀前缀：Cafe\u{301}   阅读器\n进度 + \"Alpha\"."
        try await source.indexSearchUnit(0, passages: [], in: first)
        try await source.indexSearchUnit(1, passages: ["", text, "另一处阅读器"], in: first)
        try await source.indexSearchUnit(1, passages: ["Existing unit is immutable"], in: first)
        try await source.indexSearchUnit(0, passages: ["阅读器安装"], in: second)
        try await source.indexSearchUnit(0, passages: ["New revision"], in: revision)
        let databaseURL = root.appending(path: "Library.sqlite")
        try runTestSQL("""
            INSERT INTO reader_search_units (corpus, unit) VALUES ('1:epub:one:original', 9);
            INSERT INTO reader_search_passages (corpus, unit, passage, original, normalized)
            VALUES ('1:epub:one:original', 9, 0, CAST('old ruby projection' AS BLOB), 'old ruby projection');
            """, at: databaseURL)

        let reopened = ReaderLibrary(root: root)
        let cached = try await reopened.indexedSearchUnits(for: first)
        let staleProjection = try await reopened.searchIndexedText("old ruby projection", in: first, unit: nil, limit: 8)
        let search = ReaderSearchText.normalize("CAFÉ 阅读器 进度")
        let hits = try await reopened.searchIndexedText(search, in: first, unit: nil, limit: 8)
        precondition(staleProjection.isEmpty && cached == [0, 1] && hits.count == 1 && hits[0].unit == 1 && hits[0].passage == 1)
        precondition((text as NSString).substring(with: hits[0].range) == "Cafe\u{301}   阅读器\n进度")
        precondition(hits[0].excerpt.contains("阅读器 进度") && hits[0].excerpt.contains("前缀"))
        let oneCharacter = try await reopened.searchIndexedText("阅", in: first, unit: 1, limit: 8)
        let twoCharacters = try await reopened.searchIndexedText("阅读", in: first, unit: 1, limit: 8)
        let quoted = try await reopened.searchIndexedText("\"alpha\"", in: first, unit: nil, limit: 8)
        let literalWildcard = try await reopened.searchIndexedText("alp*", in: first, unit: nil, limit: 8)
        let substring = try await reopened.searchIndexedText("读器安", in: second, unit: nil, limit: 8)
        let noRevisionBleed = try await reopened.searchIndexedText("阅读器", in: revision, unit: nil, limit: 8)
        precondition(oneCharacter.count == 2 && twoCharacters.count == 2 && quoted.count == 1)
        precondition(literalWildcard.isEmpty && substring.count == 1 && noRevisionBleed.isEmpty)
        let rapid = try await reopened.searchIndexedText("阅读器", in: first, unit: nil, limit: 1)
        precondition(rapid.first?.passage == 1 && rapid.count == 1)
        let aiCorpus = ReaderSearchDocument(bookID: "ai-search", fingerprint: "original", format: .epub)
        let otherEdition = ReaderSearchDocument(bookID: "ai-search", fingerprint: "other", format: .epub)
        try await reopened.indexSearchUnit(0, passages: [String(repeating: "freight ", count: 120)], in: aiCorpus)
        try await reopened.indexSearchUnit(1, passages: ["Freight and refrigeration keep the produce fresh.", "Another freight service."],
                                          in: aiCorpus)
        try await reopened.indexSearchUnit(2, passages: ["Refrigeration uses a different system here."], in: aiCorpus)
        try await reopened.indexSearchUnit(0, passages: ["Freight refrigeration across a separate version."], in: otherEdition)
        let question = "Which chapters discuss freight and refrigeration?"
        let ranked = try await ReaderAIBookSearch.hits(for: question, in: aiCorpus, library: reopened)
        precondition(ranked.map(\.unit) == [1, 0, 2, 1] && ranked.first?.passage == 0,
                     "Rank by different matching terms, with one passage per section before additional matches")
        let otherHits = try await ReaderAIBookSearch.hits(for: question, in: otherEdition, library: reopened)
        precondition(otherHits.count == 1 && otherHits[0].excerpt.contains("separate version"))
        let aiSearchSession = ReaderSearchSession()
        aiSearchSession.open(.init(document: aiCorpus, unitCount: 3, library: reopened) { _ in [] })
        aiSearchSession.cancel()
        let ready = try await aiSearchSession.aiBookHits(for: question)
        precondition(ready.map(\.id) == ranked.map(\.id))
        aiSearchSession.open(.init(document: otherEdition, unitCount: 2, library: reopened) { _ in
            throw ReaderFailure.missingBook
        })
        aiSearchSession.cancel()
        do {
            _ = try await aiSearchSession.aiBookHits(for: question)
            preconditionFailure("AI book search used an incomplete index")
        } catch ReaderAIBookSearch.Failure.preparing(let indexed, let total) {
            precondition(indexed == 1 && total == 2)
        }
        aiSearchSession.stop()
        let queue = try await reopened.pendingCloudChanges()
        precondition(queue.isEmpty)

        try await reopened.clearSearchIndex(for: first)
        try runTestSQL("""
            CREATE TEMP TABLE verify_empty_search_index (count INTEGER CHECK (count = 0));
            INSERT INTO verify_empty_search_index SELECT count(*) FROM reader_search_passages WHERE corpus = '1:epub:one:original';
            INSERT INTO verify_empty_search_index SELECT count(*) FROM reader_search_units WHERE corpus = '1:epub:one:original';
            """, at: databaseURL)
        try await reopened.indexSearchUnit(0, passages: ["Only the replacement"], in: first)
        let deleted = try await reopened.searchIndexedText("阅读器", in: first, unit: nil, limit: 8)
        let unaffected = try await reopened.searchIndexedText("阅读器", in: second, unit: nil, limit: 8)
        precondition(deleted.isEmpty && unaffected.count == 1)

        let url = root.appending(path: "Text.pdf")
        var box = CGRect(x: 0, y: 0, width: 320, height: 240)
        guard let canvas = CGContext(url as CFURL, mediaBox: &box, nil) else {
            preconditionFailure("Could not create text fixture")
        }
        canvas.beginPDFPage(nil)
        canvas.textPosition = CGPoint(x: 20, y: 200)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "The precise needle appears here.")), canvas)
        canvas.endPDFPage()
        canvas.closePDF()
        let pages = ReaderPDFSearchPages(file: url)
        let pdf = ReaderSearchDocument(bookID: "three", fingerprint: "original", format: .pdf)
        try await reopened.indexSearchUnit(0, passages: pages.passages(on: 0), in: pdf)
        let pdfMatches = try await reopened.searchIndexedText("precise needle", in: pdf, unit: nil, limit: 8)
        guard let page = PDFDocument(url: url)?.page(at: 0), let match = pdfMatches.first,
              NSMaxRange(match.range) <= page.numberOfCharacters else {
            preconditionFailure("Missing PDF text search result")
        }
        precondition(page.selection(for: match.range)?.string == "precise needle")
        let readable = PDFDocument(url: url)!
        let fingerprint = String(repeating: "d", count: 64)
        let pagesIDs = ReaderPDFAnchor.originalPages(count: readable.pageCount)
        let retrieved = ReaderAIPDFCitation.bookPassage(for: match, in: readable, fingerprint: fingerprint, pageIDs: pagesIDs)!
        precondition(retrieved.text == "The precise needle appears here.")
        precondition(ReaderAIPDFCitation.resolve(retrieved.citation!, in: readable, fingerprint: fingerprint, pageIDs: pagesIDs) != nil)
        let stale = ReaderSearchHit(unit: 0, passage: 0, range: match.range, match: "stale", excerpt: "stale")
        precondition(ReaderAIPDFCitation.bookPassage(for: stale, in: readable, fingerprint: fingerprint, pageIDs: pagesIDs) == nil)

        let lockedURL = root.appending(path: "Locked.pdf")
        let permissions: [CFString: Any] = [kCGPDFContextOwnerPassword: "fixture-owner",
                                           kCGPDFContextUserPassword: "fixture-password"]
        guard let locked = CGContext(lockedURL as CFURL, mediaBox: &box, permissions as CFDictionary) else {
            preconditionFailure("Could not create encrypted fixture")
        }
        locked.beginPDFPage(nil)
        locked.textPosition = CGPoint(x: 20, y: 200)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Encrypted fixture.")), locked)
        locked.endPDFPage()
        locked.closePDF()
        precondition(PDFDocument(url: lockedURL)?.isLocked == true)
        do {
            _ = try await ReaderPDFSearchPages(file: lockedURL).passages(on: 0)
            preconditionFailure("An encrypted PDF was exposed to the persistent index")
        } catch ReaderFailure.missingBook {}
    }

    private static func checkLibraryBackup(root: URL, first: URL, second: URL) async throws {
        let source = ReaderLibrary(root: root.appending(path: "Source"))
        let one = try await source.importBook(from: first)
        let two = try await source.importBook(from: second)
        let original = try await source.file(for: one)
        let cloudOnly = try await source.file(for: two)
        let revision = try await source.savePDFRevision(from: second, bookID: one.id,
            expectedParent: nil, pages: ReaderPDFAnchor.originalPages(count: 3))
        let revisionURL = try await source.file(for: revision)
        let location = ReaderLocation(pageIndex: 1, pdfPageID: "original-1", progression: 0.5)
        try await source.savePosition(location, for: one.id, reachedEnd: false)
        try await source.setStatus(.finished, for: one.id)
        try await source.addBookmark(ReaderBookmark(bookID: one.id, location: location, title: "Second page"))
        let collection = try await source.addCollection(name: "Archive Collection")
        try await source.addBooks([one.id, two.id], to: collection.id)
        try await source.setRemoved(true, for: two.id)
        let mark = ReaderPDFMark(bookID: one.id, pageIndex: 0, pageID: "original-0",
                                 bounds: CGRect(x: 10, y: 20, width: 30, height: 40),
                                 kind: .note, contents: "Archived")
        try await source.addPDFMarks([mark])
        let frozen = try await source.freezeBackup()
        try FileManager.default.removeItem(at: original)
        try await source.updateMetadata(one.id, title: "After Snapshot", author: "")
        let package = try await ReaderBackupArchive.create(from: frozen)
        let destination = root.appending(path: ReaderBackupArchive.filename)
        try Data("Previous backup".utf8).write(to: destination)
        try ReaderBackupArchive.publish(package, to: destination)
        let previous = try Data(contentsOf: destination)
        let contents = try ReaderBackupArchive.read(destination)
        let target = ReaderLibrary(root: root.appending(path: "Target"))
        _ = try await target.importBook(from: first)
        try await target.updateMetadata(one.id, title: "Current Title", author: "")
        try await target.setStatus(.wantToRead, for: one.id)
        let preview = try await target.previewRestore(contents)
        precondition(preview.conflicts.map(\.id) == [one.id] && preview.newRecords == 7)
        try await target.updateMetadata(one.id, title: "Edited During Review", author: "")
        do {
            try await target.restoreBackup(preview, replaceConflicts: true)
            preconditionFailure("The restore used a stale conflict preview")
        } catch ReaderBackupError.libraryChanged {}
        let latest = try await target.previewRestore(contents)
        try await target.restoreBackup(latest, replaceConflicts: false)
        var restored = try await target.snapshot()
        precondition(restored.books.first { $0.id == one.id }?.title == "Edited During Review")
        precondition(restored.books.first { $0.id == one.id }?.status == .wantToRead)
        precondition(restored.books.first { $0.id == two.id }?.removedAt != nil)
        precondition(restored.collections == [collection] && restored.entries.count == 2)
        precondition(restored.bookmarks.first?.location == location && restored.localBooks == [one.id, two.id])
        let overwrite = try await target.previewRestore(contents)
        try await target.restoreBackup(overwrite, replaceConflicts: true)
        restored = try await target.snapshot()
        let restoredBook = restored.books.first { $0.id == one.id }
        precondition(restoredBook?.location == location && restoredBook?.pdfRevisionID == revision.id)
        precondition(restoredBook?.status == .finished && restoredBook?.manualStatusRevision?.sequence == 2)
        let marks = try await target.pdfMarks(for: one.id)
        precondition(marks == [mark])
        let restoredRevision = try await target.file(for: revision)
        let restoredBytes = try Data(contentsOf: restoredRevision)
        let originalBytes = try Data(contentsOf: second)
        precondition(restoredBytes == originalBytes)

        let rollbackRoot = root.appending(path: "Rollback")
        let rollback = ReaderLibrary(root: rollbackRoot)
        let plan = try await rollback.previewRestore(contents)
        let books = contents.catalog.books.sorted { $0.id < $1.id }
        let corrupt = rollbackRoot.appending(path: "Books/\(books[1].id).pdf")
        let corruptBytes = Data("Damaged local file".utf8)
        try corruptBytes.write(to: corrupt)
        do {
            try await rollback.restoreBackup(plan, replaceConflicts: false)
            preconditionFailure("A conflicting file was overwritten during restoration")
        } catch ReaderBackupError.unavailableFiles {}
        let rollbackState = try await rollback.snapshot()
        let rollbackChanges = try await rollback.pendingCloudChanges()
        let keptBytes = try Data(contentsOf: corrupt)
        precondition(rollbackState.books.isEmpty && rollbackChanges.isEmpty && keptBytes == corruptBytes)
        precondition(!FileManager.default.fileExists(atPath: rollbackRoot.appending(path: "Books/\(books[0].id).pdf").path))

        try FileManager.default.removeItem(at: cloudOnly)
        try FileManager.default.removeItem(at: revisionURL)
        let evicted = try await source.freezeBackup()
        precondition(evicted.localFiles.isEmpty)
        do {
            _ = try await ReaderBackupArchive.create(from: evicted) { file, url in
                if file.fingerprint == one.id { try FileManager.default.copyItem(at: first, to: url) }
                else { throw ReaderFailure.cloudFileNotReady }
            }
            preconditionFailure("A partial cloud backup was accepted")
        } catch ReaderBackupError.unavailableFiles(let files) {
            precondition(files.count == 1)
        }
        let previousAfterFailure = try Data(contentsOf: destination)
        precondition(previousAfterFailure == previous)
        let downloaded = try await ReaderBackupArchive.create(from: evicted) { file, url in
            try FileManager.default.copyItem(at: file.fingerprint == one.id ? first : second, to: url)
        }
        let cloudContents = try ReaderBackupArchive.read(downloaded.url)
        precondition(cloudContents.catalog.books.count == 2 && cloudContents.catalog.revisions == [revision])
        let evictedState = try await source.snapshot()
        precondition(evictedState.localBooks.isEmpty)

        for bytes in [Data(previous.dropLast()), previous + Data([0]), previous.dropLast() + Data([previous.last! ^ 1])] {
            let damaged = root.appending(path: "damaged.synomancerlibrary")
            try bytes.write(to: damaged)
            do {
                _ = try ReaderBackupArchive.read(damaged)
                preconditionFailure("A damaged library backup was accepted")
            } catch ReaderBackupError.invalidArchive {}
        }
    }

    private static func checkCloudRetryDelay() {
        let network = CKError(.networkFailure)
        let throttled = CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 135.0])
        let invalidHint = CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: Double.infinity])
        let quota = CKError(.quotaExceeded)
        let partial = CKError(.partialFailure, userInfo: [
            CKPartialErrorsByItemIDKey: ["original": throttled, "revision": network, "other": quota]
        ])
        let permanent = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["original": quota]])
        precondition(ReaderCloudRetry.delay(for: CKError(.changeTokenExpired), minimum: 2) == 2)
        precondition(ReaderCloudRetry.delay(for: network, minimum: 8) == 8)
        precondition(ReaderCloudRetry.delay(for: throttled, minimum: 60) == 135)
        precondition(ReaderCloudRetry.delay(for: partial, minimum: 2) == 135)
        precondition(ReaderCloudRetry.delay(for: invalidHint, minimum: 4) == 4)
        precondition(ReaderCloudRetry.delay(for: permanent, minimum: 2) == nil)
    }

    private static func checkLegacyCloudAssetQueue(root: URL, first: URL, second: URL) async throws {
        let library = ReaderLibrary(root: root)
        let original = try await library.importBook(from: first)
        let other = try await library.importBook(from: second)
        let sharedFile = ReaderFileIdentity(other)
        _ = try await library.savePDFRevision(from: second, bookID: original.id, expectedParent: nil,
                                              pages: ReaderPDFAnchor.originalPages(count: 3))
        let originalAsset = ReaderLegacyCloudAsset(bookID: original.id, file: ReaderFileIdentity(original))
        let migratedRevision = ReaderLegacyCloudAsset(bookID: original.id, file: sharedFile)
        let otherOriginal = ReaderLegacyCloudAsset(bookID: other.id, file: sharedFile)
        for asset in [originalAsset, migratedRevision, migratedRevision, otherOriginal] {
            let queued = try await library.queueLegacyCloudAsset(asset)
            precondition(queued)
        }
        let replay = ReaderLibrary(root: root)
        let pending = try await replay.pendingLegacyCloudAssets(limit: 8)
        precondition(pending == [originalAsset, migratedRevision, otherOriginal])
        let retry = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 60)
        try await replay.deferLegacyCloudAsset(migratedRevision, until: retry)
        let readyNow = try await replay.nextLegacyCloudAssetAttempt()
        precondition(readyNow == Date(timeIntervalSince1970: 0))
        let eligible = try await library.pendingLegacyCloudAssets(limit: 8)
        precondition(eligible == [originalAsset, otherOriginal])
        let database = try ReaderDatabase(url: root.appending(path: "Library.sqlite"))
        let future = try database.pendingLegacyCloudAssets(limit: 8, now: retry)
        precondition(future == pending)

        let later = retry.addingTimeInterval(60)
        try await replay.deferLegacyCloudAsset(originalAsset, until: later)
        try await replay.deferLegacyCloudAsset(otherOriginal, until: later)
        let restarted = ReaderLibrary(root: root)
        let earliest = try await restarted.nextLegacyCloudAssetAttempt()
        let waiting = try await restarted.pendingLegacyCloudAssets(limit: 8)
        precondition(waiting.isEmpty && earliest == retry)
        let due = try database.pendingLegacyCloudAssets(limit: 8, now: retry)
        precondition(due == [migratedRevision])

        try await replay.setRemoved(true, for: original.id)
        try await replay.closeDeletedBook(original.generation)
        let afterClosure = try database.pendingLegacyCloudAssets(limit: 8, now: later)
        precondition(afterClosure == [otherOriginal])
        let nextAfterClosure = try await restarted.nextLegacyCloudAssetAttempt()
        precondition(nextAfterClosure == later)
        let reimported = try await replay.importBook(from: first)
        precondition(reimported.generation.number == 1)
        let acceptedOldScope = try await library.queueLegacyCloudAsset(originalAsset)
        precondition(!acceptedOldScope)
        try await library.finishLegacyCloudAsset(otherOriginal)
        let finished = try await replay.pendingLegacyCloudAssets(limit: 1)
        let nextAfterFinishing = try await restarted.nextLegacyCloudAssetAttempt()
        precondition(finished.isEmpty && nextAfterFinishing == nil)
    }

    private static func checkBackupAfterPermanentDeletion(root: URL, first: URL, second: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Library"))
        let book = try await library.importBook(from: first)
        let oldFile = try await library.file(for: book)
        let pages = ReaderPDFAnchor.originalPages(count: 3)
        let markdown = "![[\(first.lastPathComponent)#page=2]]"
        let originalHost = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                              title: "Original page", source: Data(markdown.utf8))
        let parent = try await library.savePDFRevision(from: second, bookID: book.id, expectedParent: nil, pages: pages)
        let historicalHost = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                                title: "Historical page", source: Data(markdown.utf8))
        guard case .pdf(let originalAnchor)? = originalHost.embedBindings?.first?.target,
              case .pdf(let historicalAnchor)? = historicalHost.embedBindings?.first?.target else {
            preconditionFailure("The test note did not bind the original and historical PDF editions")
        }
        let originalCitation = originalAnchor.citation(label: "Original page")
        let historicalCitation = historicalAnchor.citation(label: "Historical page")
        let excerpt = ReaderNoteExcerptDraft(book: book, revision: parent.id, target: historicalCitation.target, quote: "")
        let excerptNote = try await library.saveExcerpt(excerpt, comment: "Archive the position.", to: nil,
                                                         title: "Historic position citation", operation: UUID())
        let latest = try await library.savePDFRevision(from: second, bookID: book.id, expectedParent: parent.id,
                                                       pages: [pages[1], pages[2], pages[0]])
        let location = ReaderLocation(pageIndex: 1, pdfPageID: pages[2], progression: 0.5)
        let bookmark = ReaderBookmark(bookID: book.id, location: location, title: "Archived Bookmark")
        let mark = ReaderPDFMark(bookID: book.id, pageIndex: 1, pageID: pages[2],
                                 bounds: CGRect(x: 10, y: 20, width: 30, height: 40), kind: .note, contents: "Archived Note")
        let collection = try await library.addCollection(name: "Keep These Books")
        try await library.addBooks([book.id], to: collection.id)
        try await library.addBookmark(bookmark)
        try await library.addPDFMarks([mark])
        try await library.savePosition(location, for: book.id, reachedEnd: false)

        let oldChanges = try await library.pendingCloudChanges()
        let snapshot = try await library.freezeBackup()
        let archive = try await ReaderBackupArchive.create(from: snapshot)
        let contents = try ReaderBackupArchive.read(archive.url)
        let stale = try await library.previewRestore(contents)
        try await library.setRemoved(true, for: book.id)
        try await library.closeDeletedBook(book.generation)
        try await library.drainClosedFileCleanup()
        do {
            try await library.restoreBackup(stale, replaceConflicts: true)
            preconditionFailure("Restore accepted a preview for a generation that was closed")
        } catch ReaderBackupError.libraryChanged {}
        precondition(!FileManager.default.fileExists(atPath: oldFile.path))

        let preview = try await library.previewRestore(contents)
        precondition(preview.destinationGenerations == [book.id: 1] && preview.conflicts.isEmpty)
        try await library.restoreBackup(preview, replaceConflicts: false)
        let state = try await library.snapshot()
        guard let restored = state.books.first else { preconditionFailure("Backup book was not restored") }
        let restoredFile = try await library.file(for: restored)
        precondition(restored.generation.number == 1 && restored.removedAt == nil && restored.location == location)
        precondition(restoredFile != oldFile && state.localBooks == [book.id])
        guard let selected = restored.pdfRevisionID, let revision = try await library.pdfRevision(selected, for: book.id),
              let parentID = revision.parentID, let restoredParent = try await library.pdfRevision(parentID, for: book.id) else {
            preconditionFailure("Backup PDF revision history was not restored")
        }
        precondition(revision.id != latest.id && revision.pages == latest.pages && revision.file == latest.file)
        precondition(restoredParent.id != parent.id && restoredParent.pages == parent.pages)
        let originalEdition = try await library.citedBookEdition(for: originalCitation)
        let historicalEdition = try await library.citedBookEdition(for: excerpt.citation)
        precondition(originalEdition.book.generation == restored.generation && originalEdition.file.fingerprint == book.id)
        precondition(historicalEdition.source == .book(restored.generation, revision: restoredParent.id.lowercased()))
        precondition(historicalEdition.content == .pdf(restoredParent) && !historicalEdition.isCurrent)
        let embed = ReaderNoteEmbed.matches(in: historicalHost.source)[0]
        guard case .pdf(_, 2, let bound, _) = try await library.contentForNoteEmbed(
            embed, from: historicalHost, source: markdown, trail: [historicalHost.noteID]
        ), bound == historicalAnchor else { preconditionFailure("Restored embed lost the archived page") }
        let restoredHistoryFile = try await library.file(for: restoredParent)
        let archivedFile = restoredHistoryFile.appendingPathExtension("fixture")
        try FileManager.default.moveItem(at: restoredHistoryFile, to: archivedFile)
        guard case .pdfNeedsDownload(_, 2, let download) = try await library.contentForNoteEmbed(
            embed, from: historicalHost, source: markdown, trail: [historicalHost.noteID]
        ), download == historicalAnchor else { preconditionFailure("Restored embed no longer requested the exact archive") }
        try await library.downloadPDFForNoteEmbed(download) { request in
            guard case .pdf(let selected) = request, selected == restoredParent
            else { preconditionFailure("An old citation tried to download the closed generation") }
            _ = try await library.installCloudRevision(archivedFile, for: selected)
        }
        let notes = try await library.pdfMarks(for: book.id)
        precondition(notes.count == 1 && notes[0].id != mark.id && notes[0].pageID == mark.pageID)
        precondition(notes[0].contents == mark.contents && notes[0].libraryGeneration == 1)
        precondition(state.bookmarks.count == 1 && state.bookmarks[0].id != bookmark.id)
        precondition(state.bookmarks[0].location == bookmark.location && state.bookmarks[0].libraryGeneration == 1)
        precondition(state.entries.count == 1 && state.entries[0].collectionID == collection.id)
        precondition(state.entries[0].libraryGeneration == 1)

        let newChanges = try await library.pendingCloudChanges()
        let scopes = Set(try newChanges.compactMap { try $0.scope() })
        precondition(scopes == [restored.generation])
        let repeated = try await library.previewRestore(contents)
        precondition(repeated.newRecords == 0 && repeated.conflicts.isEmpty)
        try await library.restoreBackup(repeated, replaceConflicts: false)
        let afterRepeat = try await library.pendingCloudChanges()
        precondition(Set(afterRepeat.map(\.version)) == Set(newChanges.map(\.version)))

        let peer = ReaderLibrary(root: root.appending(path: "Peer"))
        for (step, records) in [oldChanges, newChanges, oldChanges].enumerated() {
            let field = Data([UInt8(step)])
            try await peer.stageCloudChanges(records.map { ReaderRemoteRecord(change: $0, systemFields: field) })
            _ = try await peer.advanceCloudCheckpoint("test", to: field)
        }
        let peerState = try await peer.snapshot()
        let peerNotes = try await peer.pdfMarks(for: book.id)
        let peerRevisions = try await peer.pdfRevisions(for: book.id)
        precondition(peerState.books == [restored] && peerState.entries == state.entries && peerState.bookmarks == state.bookmarks)
        precondition(peerNotes == notes && Set(peerRevisions.map(\.id)) == [revision.id, restoredParent.id])
        let peerOriginal = try await peer.citedBookEdition(for: originalCitation)
        let peerHistorical = try await peer.citedBookEdition(for: historicalCitation)
        precondition(peerOriginal.source == originalEdition.source && peerHistorical.source == historicalEdition.source)
        let legacyRecords = try newChanges.filter { $0.kind == .book || $0.kind.isFileRevision }.map { change in
            let data = try JSONSerialization.jsonObject(with: change.payload!) as! [String: Any]
            let known = data.filter { $0.key != ReaderRestoredBookSource.field }
            return ReaderRemoteRecord(change: .init(kind: change.kind, id: change.id, version: "legacy-\(change.version)",
                                                     payload: try JSONSerialization.data(withJSONObject: known)),
                                      systemFields: Data([3]))
        }
        try await peer.stageCloudChanges(legacyRecords)
        _ = try await peer.advanceCloudCheckpoint("test", to: Data([3]))
        let peerOriginalAfterReplay = try await peer.citedBookEdition(for: originalCitation)
        let peerHistoryAfterReplay = try await peer.citedBookEdition(for: historicalCitation)
        precondition(peerOriginalAfterReplay.source == originalEdition.source && peerHistoryAfterReplay.source == historicalEdition.source)
        let restoredArchive = try await ReaderBackupArchive.create(from: library.freezeBackup())
        let restoredContents = try ReaderBackupArchive.read(restoredArchive.url)

        // An older backup can also be merged into a copy the reader has already reimported.
        try await library.setRemoved(true, for: book.id)
        try await library.closeDeletedBook(restored.generation)
        let reimported = try await library.importBook(from: first)
        for citation in [originalCitation, historicalCitation] {
            do {
                _ = try await library.citedBookEdition(for: citation)
                preconditionFailure("A new import reopened a citation from the deleted generation")
            } catch ReaderAINoteCitationError.sourceUnavailable {}
        }
        try await library.updateMetadata(book.id, title: "Current Title", author: "")
        let merge = try await library.previewRestore(contents)
        precondition(merge.destinationGenerations == [book.id: 2] && merge.conflicts.map(\.id) == [book.id])
        try await library.restoreBackup(merge, replaceConflicts: false)
        let retained = try await library.snapshot()
        precondition(retained.books[0].generation == reimported.generation && retained.books[0].title == "Current Title")
        let used = try await library.previewRestore(contents)
        try await library.restoreBackup(used, replaceConflicts: true)
        try await library.drainClosedFileCleanup()
        let chosen = try await library.snapshot()
        precondition(chosen.books[0].generation == reimported.generation && chosen.books[0].title == book.title)
        precondition(chosen.books[0].pdfRevisionID != restored.pdfRevisionID && chosen.books[0].pdfRevisionID != latest.id)
        precondition(chosen.localBooks == [book.id])
        let mergedSource = try await library.citedBookEdition(for: originalCitation)
        precondition(mergedSource.book.generation == reimported.generation)

        try await library.setRemoved(true, for: book.id)
        try await library.closeDeletedBook(reimported.generation)
        let chain = try await library.previewRestore(restoredContents)
        try await library.restoreBackup(chain, replaceConflicts: false)
        let archivedReference = ReaderSourceCitation(source: historicalEdition.source, target: historicalCitation.target)
        let chainedHistory = try await library.citedBookEdition(for: historicalCitation)
        let intermediateHistory = try await library.citedBookEdition(for: archivedReference)
        let chainedOriginal = try await library.citedBookEdition(for: originalCitation)
        precondition(chainedHistory == intermediateHistory && chainedHistory.book.generation.number == 3
                     && chainedHistory.file == historicalEdition.file && chainedOriginal.file == originalEdition.file)
        let saved = try await library.personalNotes().map(\.current)
        precondition(saved.contains(originalHost) && saved.contains(historicalHost) && saved.contains(excerptNote))
        print("Backup restore preserved exact PDF embed and excerpt origins through two generations and older-client replay")
    }

    @MainActor
    private static func checkWebAppearance(in root: URL) async throws {
        let original = try makeSpineSelectionEPUB(in: root)
        let secondSource = try makeSpineSelectionEPUB(in: root, changed: true)
        let home = root.appending(path: "Library")
        let library = ReaderLibrary(root: home)
        let first = try await library.importBook(from: original)
        let second = try await library.importBook(from: secondSource)
        var reader: ReaderWebAppearanceStore? = ReaderWebAppearanceStore(library: library)
        let otherReader = ReaderWebAppearanceStore(library: ReaderLibrary(root: home))
        let initial = await reader?.load(for: first.generation)
        precondition(initial == ReaderWebAppearance())
        _ = await otherReader.load(for: first.generation)
        let differentLibrary = ReaderLibrary(root: root.appending(path: "Other Library"))
        let sameBook = try await differentLibrary.importBook(from: original)
        precondition(sameBook.generation == first.generation)
        let differentReader = ReaderWebAppearanceStore(library: differentLibrary)
        _ = await differentReader.load(for: sameBook.generation)
        let pending = try await library.pendingCloudChanges()
        let appearance = ReaderWebAppearance(theme: .dark, flow: .scrolled, font: .serif, textSize: 140,
                                             lineSpacing: .relaxed, letterSpacing: .wide, margins: .narrow,
                                             columns: .single, fixedZoom: .fitWidth)
        reader?.save(.init(theme: .paper, textSize: 120), for: first.generation)
        otherReader.save(.init(theme: .paper, textSize: 130), for: first.generation)
        reader?.save(appearance, for: first.generation)
        differentReader.save(.init(theme: .paper, textSize: 150), for: sameBook.generation)
        reader = nil

        let reopenedLibrary = ReaderLibrary(root: home)
        let reopened = ReaderWebAppearanceStore(library: reopenedLibrary)
        let persisted = await reopened.load(for: first.generation)
        let other = try await reopenedLibrary.webAppearance(for: second.id)
        let different = await ReaderWebAppearanceStore(library: differentLibrary).load(for: sameBook.generation)
        precondition(persisted == appearance && other == initial && reopened.error == nil)
        precondition(different == .init(theme: .paper, textSize: 150))

        var reset = persisted
        reset.restorePublicationTypography()
        precondition(reset == ReaderWebAppearance(theme: .dark, flow: .scrolled, fixedZoom: .fitWidth))
        reopened.save(reset, for: first.generation)
        let restored = await ReaderWebAppearanceStore(library: ReaderLibrary(root: home)).load(for: first.generation)
        let updatedPending = try await reopenedLibrary.pendingCloudChanges()
        precondition(restored == reset && pending == updatedPending)
    }

    private static func checkReaderTabs(first: ReaderBook, second: ReaderBook) {
        var tabs = ReaderTabs()
        precondition(tabs.selection == .library)
        tabs.open(first)
        tabs.open(second)
        tabs.open(first)
        precondition(tabs.books.map(\.id) == [first.id, second.id] && tabs.selection == .book(first.id))
        tabs.compare(first, with: first)
        precondition(tabs.books.first?.comparisonID == first.id && tabs.books.count == 2)
        tabs.setComparison(second, in: first.id)
        precondition(tabs.books.first?.comparisonID == second.id)
        var deletedComparison = second
        deletedComparison.removedAt = Date()
        var deletedTabs = tabs
        deletedTabs.reconcile(with: [first, deletedComparison])
        precondition(deletedTabs.books.first?.comparisonID == nil && deletedTabs.selection == .book(first.id))
        let ebook = ReaderBook(id: "epub", format: .epub, bytes: 1, addedAt: Date(), title: "EPUB", author: "")
        tabs.setComparison(ebook, in: first.id)
        precondition(tabs.books.first?.comparisonID == second.id)
        tabs.select(.library)
        precondition(tabs.books.count == 2)
        tabs.select(.book(second.id))
        tabs.close(second.id)
        precondition(tabs.selection == .book(first.id))
        var renamed = first
        renamed.title = "Updated title"
        tabs.reconcile(with: [renamed])
        precondition(tabs.books.first?.title == renamed.title)
        renamed.removedAt = Date()
        tabs.reconcile(with: [renamed])
        precondition(tabs.books.isEmpty && tabs.selection == .library)
    }

    @MainActor
    private static func checkPDFTranslation(in directory: URL) throws {
        for title in ["Translate", "Translate “a passage”", "翻译“正文”", "翻譯「正文」", "“本文”を翻訳"] {
            precondition(ReaderPDFTranslation.isSystemTranslationTitle(title))
        }
        for title in ["Look Up “Translate”", "查询“翻译”", "Copy", "“翻訳”を調べる"] {
            precondition(!ReaderPDFTranslation.isSystemTranslationTitle(title))
        }
        let url = directory.appending(path: "Translation.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 600, height: 700)
        guard let pdf = CGContext(url as CFURL, mediaBox: &bounds, nil) else {
            preconditionFailure("Could not create PDF translation fixture")
        }
        func draw(_ text: String, x: CGFloat = 40, y: CGFloat, font name: String = "Helvetica", in context: CGContext? = nil) {
            let font = CTFontCreateWithName(name as CFString, 15, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
            ]))
            let canvas = context ?? pdf
            canvas.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, canvas)
        }
        pdf.beginPDFPage(nil)
        draw("The reader collects each", y: 640)
        draw("physical line in a paragraph.", y: 623)
        draw("A separate paragraph starts here", y: 586)
        draw("and continues on the next line.", y: 569)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        draw("这是一段需要合并的", y: 640, font: "PingFangSC-Regular")
        draw("中文正文。", y: 623, font: "PingFangSC-Regular")
        draw("空行后的这一段", y: 586, font: "PingFangSC-Regular")
        draw("仍然独立。", y: 569, font: "PingFangSC-Regular")
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        draw("The left column has", y: 640)
        draw("右栏是不同的", x: 328, y: 640, font: "PingFangSC-Regular")
        draw("its own paragraph.", y: 623)
        draw("一个段落。", x: 328, y: 623, font: "PingFangSC-Regular")
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        draw("A heading that spans the two parallel passages on this page", y: 664)
        draw("First English line", y: 633)
        draw("中文第一行", x: 328, y: 633, font: "PingFangSC-Regular")
        draw("and its continuation.", y: 616)
        draw("接第二行。", x: 328, y: 616, font: "PingFangSC-Regular")
        draw("A second heading that also spans both passages on this page", y: 580)
        draw("Next English line", y: 550)
        draw("中文第三行", x: 328, y: 550, font: "PingFangSC-Regular")
        draw("and its continuation.", y: 533)
        draw("接第四行。", x: 328, y: 533, font: "PingFangSC-Regular")
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        draw("A short translation", y: 640)
        draw("右栏", x: 328, y: 640, font: "PingFangSC-Regular")
        draw("continues on the left.", y: 623)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        draw("A heading that spans the two parallel passages on this page", y: 664)
        draw("A single line.", y: 633)
        draw("右栏的第一行", x: 328, y: 633, font: "PingFangSC-Regular")
        draw("继续。", x: 328, y: 616, font: "PingFangSC-Regular")
        pdf.endPDFPage()
        let outgoing = "今早晨雾散了。"
        let incoming = "船已平安靠岸。"
        func chinese(_ text: String, x: CGFloat, y: CGFloat) { draw(text, x: x, y: y, font: "PingFangSC-Regular") }
        for continuation in [true, false] {
            pdf.beginPDFPage(nil)
            chinese(continuation ? "码头还很安静。" : "靠近码头的渔船已在水面等候。", x: 40, y: 640)
            chinese(outgoing, x: 40, y: 623)
            chinese(incoming, x: continuation ? 328 : 356, y: 640)
            chinese("远处传来汽笛。", x: 328, y: 623)
            pdf.endPDFPage()
        }
        for continuation in [true, false] {
            pdf.beginPDFPage(nil)
            chinese("码头还很安静。", x: 40, y: 132)
            chinese("远处传来汽笛。", x: 40, y: 115)
            chinese(continuation ? "码头还很安静。" : "靠近码头的渔船已在水面等候。", x: 328, y: 132)
            chinese(outgoing, x: 328, y: 115)
            pdf.endPDFPage()
            pdf.beginPDFPage(nil)
            chinese(incoming, x: continuation ? 40 : 68, y: 640)
            chinese("远处传来汽笛。", x: 40, y: 623)
            chinese("码头还很安静。", x: 328, y: 640)
            chinese("远处传来汽笛。", x: 328, y: 623)
            pdf.endPDFPage()
        }
        let secondLine = "码头传来汽笛。"
        let nextPageLine = "旅客有序登船。"
        let columnHeader = "跨栏样书页眉"
        for (breaksAtColumn, pageNumber) in [(true, 31), (false, 33)] {
            pdf.beginPDFPage(nil)
            chinese(columnHeader, x: 40, y: 680)
            chinese(breaksAtColumn ? "靠近码头的渔船已在水面等候。" : "码头还很安静。", x: 40, y: 640)
            chinese(outgoing, x: 40, y: 623)
            let right = breaksAtColumn ? 356.0 : 328.0
            chinese(incoming, x: right, y: 640)
            chinese(secondLine, x: right, y: 623)
            chinese("第\(pageNumber)页", x: 270, y: 29)
            pdf.endPDFPage()
            pdf.beginPDFPage(nil)
            chinese(columnHeader, x: 40, y: 680)
            chinese(nextPageLine, x: breaksAtColumn ? 40 : 68, y: 640)
            chinese("远处传来汽笛。", x: 40, y: 623)
            chinese("码头还很安静。", x: 328, y: 640)
            chinese("远处传来汽笛。", x: 328, y: 623)
            chinese("第\(pageNumber + 1)页", x: 270, y: 29)
            pdf.endPDFPage()
        }
        let runningHeader = "读书会简讯"
        pdf.beginPDFPage(nil)
        chinese(runningHeader, x: 40, y: 680)
        chinese(runningHeader, x: 40, y: 630)
        chinese("码头还很安静。", x: 40, y: 132)
        chinese(outgoing, x: 40, y: 115)
        draw("Page 21 of 44", x: 260, y: 29)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        chinese(runningHeader, x: 485, y: 680)
        chinese(incoming, x: 40, y: 630)
        chinese("远处传来汽笛。", x: 40, y: 613)
        chinese(runningHeader, x: 40, y: 554)
        draw("Page 22 of 44", x: 40, y: 29)
        pdf.endPDFPage()
        for (heading, number) in [("上卷题记", "98"), ("下卷题记", "107")] {
            pdf.beginPDFPage(nil)
            chinese(heading, x: 40, y: 681)
            chinese("相同的正文标题", x: 40, y: 646)
            chinese("正文紧接标题。", x: 40, y: 629)
            chinese("正文最后一行。", x: 40, y: 202)
            draw(number, x: 280, y: 31)
            pdf.endPDFPage()
        }
        pdf.closePDF()

        guard let document = PDFDocument(url: url) else { preconditionFailure("Could not reopen PDF translation fixture") }
        let expected = [
            "The reader collects each physical line in a paragraph.\n"
                + "A separate paragraph starts here and continues on the next line.",
            "这是一段需要合并的中文正文。\n空行后的这一段仍然独立。",
            "The left column has its own paragraph.\n右栏是不同的一个段落。",
            "A heading that spans the two parallel passages on this page\n"
                + "First English line and its continuation.\n中文第一行接第二行。\n"
                + "A second heading that also spans both passages on this page\n"
                + "Next English line and its continuation.\n中文第三行接第四行。",
            "A short translation continues on the left.\n右栏",
            "A heading that spans the two parallel passages on this page\nA single line.\n右栏的第一行继续。",
        ]
        for (index, expectedText) in expected.enumerated() {
            guard let page = document.page(at: index),
                  let selection = page.selection(for: page.bounds(for: .mediaBox)),
                  let raw = selection.string else { preconditionFailure("Missing PDF selection") }
            precondition(raw.contains("\n"))
            let prepared = ReaderPDFTranslation.text(for: selection)
            precondition(prepared == expectedText, "PDF translation page \(index): \(prepared)")
            precondition(selection.string == raw)
        }

        let visibleFingerprint = String(repeating: "f", count: 64)
        let visiblePageIDs = ReaderPDFAnchor.originalPages(count: document.pageCount)
        let visiblePages = (0...1).map { index in
            ReaderAIPDFCitation.currentPage(in: document, index: index, fingerprint: visibleFingerprint,
                                            pageIDs: visiblePageIDs)!
        }
        for (index, context) in visiblePages.enumerated() {
            precondition(!context.scope.isPartial && context.passage.text == expected[index])
            guard let target = context.passage.citation, case .pdf(_, let saved) = target.anchor else {
                preconditionFailure("Missing citation to the current PDF page")
            }
            precondition(saved.map(\.pageID) == [visiblePageIDs[index]])
            let selected = ReaderAIPDFCitation.resolve(target, in: document, fingerprint: visibleFingerprint, pageIDs: visiblePageIDs)!
            precondition(ReaderPDFTranslation.text(for: selected) == expected[index])
        }
        precondition(ReaderAIPDFCitation.currentPage(in: document, index: NSNotFound, fingerprint: visibleFingerprint,
                                                     pageIDs: visiblePageIDs) == nil)

        guard let parallelPage = document.page(at: 3), let source = parallelPage.string as NSString? else {
            preconditionFailure("Missing bilingual page")
        }
        let first = source.range(of: "English line")
        let last = source.range(of: "接第二")
        guard first.location != NSNotFound, last.location != NSNotFound,
              let partial = parallelPage.selection(for: NSUnionRange(first, last)) else {
            preconditionFailure("Missing partial selection across the two columns")
        }
        precondition(ReaderPDFTranslation.text(for: partial) == "English line and its continuation.\n中文第一行接第二")

        for (start, end, expectedText) in [
            ("English line", "continuation", "English line and its continuation\n中文第一行"),
            ("中文第一行", "接第二", "and its continuation.\n中文第一行接第二"),
            ("lish line", "and its", "lish line and its\n中文第一行"),
        ] {
            let startRange = source.range(of: start)
            let endRange = source.range(of: end)
            guard startRange.location != NSNotFound, endRange.location != NSNotFound,
                  let selection = parallelPage.selection(for: NSUnionRange(startRange, endRange)) else {
                preconditionFailure("Missing partial column selection")
            }
            precondition(ReaderPDFTranslation.text(for: selection) == expectedText)
        }

        // These selections omit the surrounding lines that establish the column width and indent.
        // The two sentences have identical wording and punctuation in every boundary fixture.
        func checkBoundary(_ spans: [(Int, String)], expected: String) {
            let selection = PDFSelection(document: document)
            for (index, phrase) in spans.reversed() {
                guard let page = document.page(at: index), let text = page.string as NSString?,
                      let piece = page.selection(for: text.range(of: phrase)) else {
                    preconditionFailure("Missing boundary fixture on page \(index)")
                }
                selection.add(piece)
            }
            let original = selection.string
            let prepared = ReaderPDFTranslation.text(for: selection)
            precondition(prepared == expected, "PDF translation boundaries on pages \(spans.map(\.0)): \(prepared)")
            precondition(selection.string == original)
            let pageIDs = ReaderPDFAnchor.originalPages(count: document.pageCount)
            let fingerprint = String(repeating: "a", count: 64)
            let passage = ReaderAIPDFCitation.capture(selection, in: document, fingerprint: fingerprint, pageIDs: pageIDs)
            precondition(passage?.text == expected)
            guard let target = passage?.citation,
                  let reopened = ReaderAIPDFCitation.resolve(target, in: document, fingerprint: fingerprint, pageIDs: pageIDs)
            else { preconditionFailure("PDF selection failed AI citation round-trip") }
            precondition(ReaderPDFTranslation.text(for: reopened) == expected)
            let wrongRevision = ReaderAIPDFCitation.resolve(target, in: document, fingerprint: String(repeating: "b", count: 64),
                                                            pageIDs: pageIDs)
            precondition(wrongRevision == nil)
            precondition(ReaderAIPDFCitation.resolve(target, in: document, fingerprint: fingerprint, pageIDs: []) == nil)
        }
        for (start, end, separator) in [(6, 6, ""), (7, 7, "\n"), (8, 9, ""), (10, 11, "\n")] {
            checkBoundary([(start, outgoing), (end, incoming)], expected: outgoing + separator + incoming)
        }
        checkBoundary([(12, outgoing), (12, incoming), (12, secondLine), (13, nextPageLine)],
                      expected: outgoing + "\n" + incoming + secondLine + nextPageLine)
        checkBoundary([(14, outgoing), (14, incoming), (14, secondLine), (15, nextPageLine)],
                      expected: outgoing + incoming + secondLine + "\n" + nextPageLine)
        for (start, number, columnBreak, pageBreak) in [(12, 31, "\n", ""), (14, 33, "", "\n")] {
            checkBoundary([(start, columnHeader), (start, outgoing), (start, incoming), (start, secondLine),
                           (start, "第\(number)页"), (start + 1, columnHeader), (start + 1, nextPageLine),
                           (start + 1, "第\(number + 1)页")],
                          expected: outgoing + columnBreak + incoming + secondLine + pageBreak + nextPageLine)
        }

        func selectPages(_ indices: [Int], region: CGRect? = nil) -> PDFSelection {
            let selection = PDFSelection(document: document)
            for index in indices {
                let page = document.page(at: index)!
                selection.add(page.selection(for: region ?? page.bounds(for: .cropBox))!)
            }
            return selection
        }
        let crossPage = selectPages([17, 16])
        let rawCrossPage = crossPage.string
        let translated = ReaderPDFTranslation.text(for: crossPage)
        let expectedBody = runningHeader + "\n码头还很安静。" + outgoing + incoming + "远处传来汽笛。\n" + runningHeader
        precondition(translated == expectedBody, "Cross-page translation retained margin text or lost body text: \(translated)")
        precondition(crossPage.string == rawCrossPage && rawCrossPage?.contains("Page 21 of 44") == true)

        let headersOnly = selectPages([17, 16], region: CGRect(x: 0, y: 660, width: 600, height: 40))
        precondition(ReaderPDFTranslation.text(for: headersOnly) == runningHeader + "\n" + runningHeader)
        let singlePage = ReaderPDFTranslation.text(for: selectPages([16]))
        precondition(singlePage.contains("Page 21 of 44"))
        let distinctMargins = ReaderPDFTranslation.text(for: selectPages([19, 18]))
        precondition(distinctMargins.contains("上卷题记") && distinctMargins.contains("下卷题记"))
        precondition(distinctMargins.contains("98") && distinctMargins.contains("107"))
        precondition(distinctMargins.components(separatedBy: "相同的正文标题").count == 3)

        let line = { (text: String, x: CGFloat, y: CGFloat) in
            ReaderPDFTranslation.Line(text: text, page: 0, bounds: CGRect(x: x, y: y, width: 125, height: 12))
        }
        precondition(ReaderPDFTranslation.text(from: [
            line("An inter\u{00AD}", 28, 0), line("national and state-", 20, 14),
            line("of-the-art example.", 20, 28), line("An indented paragraph.", 36, 42),
        ]) == "An international and state-of-the-art example.\nAn indented paragraph.")

        // The middle paragraph is offset but has no facing line in the left column.
        precondition(ReaderPDFTranslation.text(from: [
            line("First paragraph.", 20, 0), line("Offset paragraph.", 220, 32),
            line("Last paragraph.", 20, 64),
        ]) == "First paragraph.\nOffset paragraph.\nLast paragraph.")

        let restrictedURL = directory.appending(path: "Translation Restricted.pdf")
        let settings: [CFString: Any] = [kCGPDFContextOwnerPassword: "fixture-owner",
                                         kCGPDFContextUserPassword: "fixture-reader",
                                         kCGPDFContextAccessPermissions: 0]
        guard let restricted = CGContext(restrictedURL as CFURL, mediaBox: &bounds, settings as CFDictionary) else {
            preconditionFailure("Could not create copy-restricted PDF fixture")
        }
        restricted.beginPDFPage(nil)
        draw("No text may be sent to translation.", y: 640, in: restricted)
        restricted.endPDFPage()
        restricted.closePDF()
        guard let locked = PDFDocument(url: restrictedURL), locked.unlock(withPassword: "fixture-reader"),
              let page = locked.page(at: 0) else { preconditionFailure("Could not unlock copy-restricted fixture") }
        precondition(!locked.allowsCopying)
        precondition(ReaderAIPDFCitation.currentPage(in: locked, index: 0, fingerprint: visibleFingerprint,
                                                     pageIDs: [visiblePageIDs[0]]) == nil)
        if let selection = page.selection(for: page.bounds(for: .mediaBox)) {
            precondition(ReaderPDFTranslation.text(for: selection).isEmpty)
        }
        print("PDF translation paragraphs, running headers, page numbers, hyphens and copy permissions passed")
    }

    @MainActor
    private static func checkPDFSpeech(in directory: URL) throws {
        let url = directory.appending(path: "PDFSpeech.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 600, height: 700)
        let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 16, nil)
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .init(kCTFontAttributeName as String): font,
            ]))
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        context.beginPDFPage(nil)
        draw("左一。", 50, 620)
        draw("右一。", 325, 620)
        draw("左二。", 50, 594)
        context.endPDFPage()
        context.beginPDFPage(nil)
        draw("下一页。", 50, 620)
        context.endPDFPage()
        context.closePDF()

        let document = PDFDocument(url: url)!
        let page = document.page(at: 0)!
        let source = page.string! as NSString
        let left = page.selection(for: source.range(of: "左二。"))!
        let right = page.selection(for: source.range(of: "右一"))!
        let selection = PDFSelection(document: document)
        selection.add(right)
        selection.add(left)
        let recognition: [Int: [ReaderPDFRecognizedLine]] = [0: [
            .init(pageID: "first", text: "左二。", bounds: left.bounds(for: page)),
            .init(pageID: "first", text: "右二。", bounds: CGRect(x: 325, y: 589, width: 48, height: 19)),
        ]]
        func passage(_ reader: ReaderPDFSpeech?) throws -> String {
            let reader = reader!
            var cursor = reader.stream().position
            var result = ""
            while let segment = try reader.segment(after: cursor) {
                precondition(segment.end > cursor)
                result += segment.text
                cursor = segment.end
            }
            return result
        }
        let excerpt = try passage(ReaderPDFSpeech(document: document, recognition: recognition,
                                                  selection: selection, origin: .selection))
        precondition(excerpt == "左二。右一", excerpt)
        let continuation = try passage(ReaderPDFSpeech(document: document, recognition: recognition,
                                                       selection: selection, origin: .fromSelection))
        precondition(continuation == "左二。右一。右二。下一页。", continuation)
        let exact = page.selection(for: source.range(of: "二"))!.bounds(for: page)
        let position = CGPoint(x: exact.midX, y: exact.midY)
        let fromPoint = try passage(ReaderPDFSpeech(document: document, recognition: recognition,
                                                     selection: nil, origin: .point(page: 0, point: position)))
        precondition(fromPoint == "二。右一。右二。下一页。", fromPoint)
        let fromOCR = try passage(ReaderPDFSpeech(document: document, recognition: recognition,
                                                   selection: nil, origin: .point(page: 0, point: CGPoint(x: 334, y: 598))))
        precondition(fromOCR == "右二。下一页。", fromOCR)
        let recognized = recognition[0]!.last!
        let fromRecognizedWord = try passage(ReaderPDFSpeech(document: document, recognition: recognition, selection: nil,
                                                               origin: .recognized(page: 0, line: recognized.id, offset: 1)))
        precondition(fromRecognizedWord == "二。下一页。", fromRecognizedWord)
        var duplicate = recognition[0]!.first!
        duplicate.glyphs = (0..<3).map { offset in
            let character = NSRange(location: source.range(of: "左二。").location + offset, length: 1)
            return .init(range: offset..<(offset + 1), bounds: page.selection(for: character)!.bounds(for: page))
        }
        let fromDuplicate = try passage(ReaderPDFSpeech(document: document, recognition: [0: [duplicate, recognized]],
                                                         selection: nil, origin: .recognized(page: 0, line: duplicate.id, offset: 1)))
        precondition(fromDuplicate == "二。右一。右二。下一页。", fromDuplicate)

        func visibleGrapheme(_ value: String, on page: PDFPage) -> CGRect {
            let range = (page.string! as NSString).range(of: value)
            let rect = page.selection(for: range)!.bounds(for: page)
            return rect.insetBy(dx: rect.width * 0.2, dy: rect.height * 0.2)
        }
        let clip = visibleGrapheme("二", on: page)
        let zoomed = try passage(ReaderPDFSpeech(document: document, recognition: recognition, selection: nil,
                                                 origin: .viewport([.init(index: 0, region: clip)])))
        precondition(zoomed == "二。右一。右二。下一页。", zoomed)
        let next = visibleGrapheme("一", on: document.page(at: 1)!)
        let margin = ReaderPDFSpeech.VisiblePage(index: 0, region: CGRect(x: 0, y: 0, width: 600, height: 20))
        let atBoundary = try passage(ReaderPDFSpeech(document: document, recognition: recognition, selection: nil,
                                                     origin: .viewport([.init(index: 1, region: next), margin])))
        precondition(atBoundary == "一页。", atBoundary)
        precondition(ReaderPDFSpeech(document: document, recognition: recognition, selection: nil, origin: .viewport([margin])) == nil)

        let rightClip = CGRect(x: 342, y: 592, width: 12, height: 12)
        precondition(ReaderPDFSpeech(document: document, recognition: recognition, selection: nil,
                                     origin: .viewport([.init(index: 0, region: rightClip)])) == nil)
        let legacy = try passage(ReaderPDFSpeech(document: document, recognition: recognition, selection: nil,
                                                 origin: .viewport([.init(index: 0, region: recognized.bounds)])))
        precondition(legacy == "右二。下一页。", legacy)
        var scanned = recognized
        scanned.glyphs = (0..<3).map { i in
            .init(range: i..<(i + 1), bounds: CGRect(x: 325 + 16 * i, y: 589, width: 16, height: 19))
        }
        let scannedDocument = PDFDocument(url: url)!
        scannedDocument.removePage(at: 0)
        let scanPage = PDFPage()
        scanPage.setBounds(mediaBox, for: .mediaBox)
        scanPage.setBounds(CGRect(x: 30, y: 40, width: 550, height: 640), for: .cropBox)
        scanPage.rotation = 90
        scannedDocument.insert(scanPage, at: 0)
        let rotated = try passage(ReaderPDFSpeech(document: scannedDocument, recognition: [0: [scanned]], selection: nil,
                                                  origin: .viewport([.init(index: 0, region: rightClip)])))
        precondition(rotated == "二。下一页。", rotated)
        let hit = CGPoint(x: 349, y: 598)
        let fromScannedHit = try passage(ReaderPDFSpeech(document: scannedDocument, recognition: [0: [scanned]], selection: nil,
                                                        origin: .point(page: 0, point: hit)))
        precondition(fromScannedHit == "二。下一页。", fromScannedHit)
        scanned.glyphs?.remove(at: 1)
        let unmapped = try passage(ReaderPDFSpeech(document: scannedDocument, recognition: [0: [scanned]], selection: nil,
                                                   origin: .point(page: 0, point: hit)))
        precondition(unmapped.isEmpty)
        print("PDF speech preserved column order, clipped the selection, and spoke recognized text without native duplicates")
        print("PDF viewport narration skipped visible margins and began at the first exposed native or OCR grapheme")
    }

    private static func checkPDFChineseWords(in directory: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 800, height: 600)
        let font = CTFontCreateWithName("PingFang SC" as CFString, 20, nil)
        func document(_ name: String, protected: Bool = false) -> PDFDocument {
            let url = directory.appending(path: "\(name).pdf")
            let password: [CFString: Any] = [kCGPDFContextOwnerPassword: "fixture-owner",
                                            kCGPDFContextUserPassword: "fixture-user",
                                            kCGPDFContextAccessPermissions: 0]
            let context = CGContext(url as CFURL, mediaBox: &box, protected ? password as CFDictionary : nil)!
            context.beginPDFPage(nil)
            for (line, x, y) in [
                ("我们乘坐火车，又看见火", 40.0, 540.0), ("车进站。", 40, 515),
                ("三名研究生物色導師。", 450, 540), ("他們研究生物多樣性。", 450, 460),
                ("她梳理頭髮。", 40, 440),
            ] {
                context.textPosition = CGPoint(x: x, y: y)
                let text = NSAttributedString(string: line, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ])
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
            context.endPDFPage()
            context.closePDF()
            return PDFDocument(url: url)!
        }
        func hit(_ phrase: String, offset: Int, page: PDFPage, backwards: Bool = false) -> (CGPoint, NSRange) {
            let source = page.string! as NSString
            let range = source.range(of: phrase, options: backwards ? .backwards : [])
            precondition(range.location != NSNotFound)
            let glyph = source.rangeOfComposedCharacterSequence(at: range.location + offset)
            let box = page.selection(for: glyph)!.bounds(for: page)
            return (CGPoint(x: box.midX, y: box.midY), glyph)
        }
        let original = document("Chinese Word Selection")
        let page = original.page(at: 0)!
        let left = hit("火", offset: 0, page: page, backwards: true)
        let right = hit("车进站", offset: 0, page: page)
        for point in [left.0, right.0] {
            let word = ReaderPDFWordSelection.chineseWord(at: point, on: page)!
            precondition(word.text == "火车", "Expected wrapped second word, received \(word.text)")
            let ranges = (0..<word.selection.numberOfTextRanges(on: page)).map { word.selection.range(at: $0, on: page) }
            precondition(ranges.contains(where: { NSLocationInRange(left.1.location, $0) }))
            precondition(ranges.contains(where: { NSLocationInRange(right.1.location, $0) }))
            let first = hit("火车", offset: 0, page: page)
            precondition(!ranges.contains(where: { NSLocationInRange(first.1.location, $0) }))
            precondition(word.matches(word.selection.copy() as? PDFSelection))
        }
        for (phrase, offset, expected) in [("三名研究生物色導師", 4, "研究生"),
                                          ("他們研究生物多樣性", 4, "生物"), ("她梳理頭髮", 4, "頭髮")] {
            let glyph = hit(phrase, offset: offset, page: page)
            let word = ReaderPDFWordSelection.chineseWord(at: glyph.0, on: page)
            precondition(word?.text == expected, "Expected \(expected) in \(phrase), got \(word?.text ?? "none")")
        }
        precondition(ReaderPDFWordSelection.chineseWord(at: CGPoint(x: 380, y: 522), on: page) == nil)
        let restricted = document("Restricted Chinese Word Selection", protected: true)
        precondition(restricted.unlock(withPassword: "fixture-user") && !restricted.allowsCopying)
        precondition(ReaderPDFWordSelection.chineseWord(at: left.0, on: restricted.page(at: 0)!) == nil)
        print("PDF Chinese word selection preserved wrapped glyphs, distinct columns and copying permissions")
    }

    @MainActor
    private static func checkPDFTaggedTranslation(in directory: URL) throws {
        func stream(_ text: String) -> String { "<< /Length \(text.utf8.count) >>\nstream\n\(text)\nendstream" }
        let firstPage = """
        /Artifact BMC BT /F1 15 Tf 1 0 0 1 42 676 Tm (Archived document) Tj ET EMC
        /P << /MCID 0 >> BDC BT /F1 15 Tf 1 0 0 1 40 630 Tm (Read the caption separately.) Tj ET EMC
        /ChapterText /TextTag BDC q 1 0 0 1 300 0 cm BT /F1 15 Tf 26 590 Td [(The author placed the)] TJ ET Q EMC
        """
        let secondPage = "/P << /MCID 0 >> BDC BT /F1 15 Tf 1 0 0 1 40 605 Tm (continuation on another page.) Tj ET EMC"
        let paragraph = "<< /Type /StructElem /S /ChapterText /P 7 0 R /Pg 3 0 R /K [1 << /Type /MCR /Pg 4 0 R /MCID 0 >>] >>"
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R /StructTreeRoot 6 0 R /MarkInfo << /Marked true >> >>",
            "<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 700] /Contents 9 0 R /StructParents 0 /Resources << /Font << /F1 5 0 R >> /Properties << /TextTag << /MCID 1 >> >> >> >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 700] /Contents 10 0 R /StructParents 1 /Resources << /Font << /F1 5 0 R >> >> >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
            "<< /Type /StructTreeRoot /K 7 0 R /ParentTree 11 0 R /RoleMap << /ChapterText /P >> >>",
            "<< /Type /StructElem /S /Document /P 6 0 R /K [8 0 R 12 0 R] >>",
            paragraph, stream(firstPage), stream(secondPage),
            "<< /Nums [0 [12 0 R 8 0 R] 1 [8 0 R]] >>",
            "<< /Type /StructElem /S /P /P 7 0 R /Pg 3 0 R /K 0 >>",
        ]
        let document = PDFDocument(data: makeClassicPDF(objects))!
        let full = document.selectionForEntireDocument!
        let original = full.string
        precondition(ReaderPDFTranslation.text(for: full) == "The author placed the continuation on another page.\nRead the caption separately.")
        precondition(full.string == original && original?.contains("Archived document") == true)
        let author = (document.page(at: 0)!.string! as NSString).range(of: "author placed").location
        let taggedParagraph = ReaderPDFTaggedSelection.paragraph(for: full, page: 0, offset: author)!
        precondition(taggedParagraph.map(\.page) == [0, 1])
        let narrated = ReaderPDFTaggedSelection.content(for: full, startingAt: (0, author), joining: ReaderTranslationText.append)
        precondition(narrated?.text == "author placed the continuation on another page.\nRead the caption separately.")

        let partial = PDFSelection(document: document)
        for (index, phrase) in [(1, "continuation on another"), (0, "author placed"), (0, "the caption")] {
            let page = document.page(at: index)!
            partial.add(page.selection(for: (page.string! as NSString).range(of: phrase))!)
        }
        precondition(ReaderPDFTranslation.text(for: partial) == "author placed continuation on another\nthe caption")
        let page = document.page(at: 0)!
        let artifactOnly = page.selection(for: (page.string! as NSString).range(of: "Archived document"))!
        precondition(ReaderPDFTranslation.text(for: artifactOnly) == "Archived document")
        let artifactRegion = ReaderPDFSpeech.VisiblePage(index: 0, region: artifactOnly.bounds(for: page))
        precondition(ReaderPDFSpeech(document: document, recognition: [:], selection: nil,
                                     origin: .viewport([artifactRegion])) == nil)
        let order = ReaderPDFSpeech(document: document, recognition: [:], selection: nil,
                                    origin: .viewport([.init(index: 0, region: page.bounds(for: .cropBox))]))!
        let firstTagged = try order.segment(after: order.stream().position)
        precondition(firstTagged?.text == "The author placed the")

        // A selected run may not be omitted if the tag tree is incomplete or contradictory.
        for invalid in [paragraph.replacingOccurrences(of: "/K [1", with: "/K [99"),
                        paragraph.replacingOccurrences(of: "/K [1", with: "/K [1 0")] {
            objects[7] = invalid
            let damaged = PDFDocument(data: makeClassicPDF(objects))!
            let selection = damaged.selectionForEntireDocument!
            precondition(ReaderPDFTaggedSelection.text(for: selection, joining: { $1 += $0 }) == nil)
            let fallback = ReaderPDFTranslation.text(for: selection)
            precondition(fallback.contains("Read the caption") && fallback.contains("The author placed the")
                         && fallback.contains("continuation on another page."))
        }

        let url = directory.appending(path: "TaggedChinese.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 600, height: 700)
        let context = CGContext(url as CFURL, mediaBox: &mediaBox, nil)!
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 15, nil)
        func draw(_ value: String, x: CGFloat, y: CGFloat) {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
                .init(kCTFontAttributeName as String): font,
            ]))
            context.textPosition = CGPoint(x: x, y: y)
            CTLineDraw(line, context)
        }
        context.beginPDFPage(nil)
        CGPDFContextBeginTag(context, .paragraph, [:] as CFDictionary)
        draw("我们乘坐火车，又", x: 40, y: 620)
        draw("看见火车进站。", x: 326, y: 648)
        CGPDFContextEndTag(context)
        CGPDFContextBeginTag(context, .paragraph, [:] as CFDictionary)
        draw("明天继续旅行。", x: 40, y: 570)
        CGPDFContextEndTag(context)
        context.endPDFPage()
        context.closePDF()
        let cjk = PDFDocument(url: url)!
        let cjkSelection = cjk.selectionForEntireDocument!
        precondition(ReaderPDFTranslation.text(for: cjkSelection) == "我们乘坐火车，又看见火车进站。\n明天继续旅行。")
        print("Tagged PDF translation preserved author order, cross-page paragraphs, partial selections and safe fallback")
    }

    @MainActor
    private static func checkPDFActionPolicy(source: URL) throws {
        guard let document = PDFDocument(url: source), let firstPage = document.page(at: 0),
              let secondPage = document.page(at: 1), let foreign = PDFDocument(url: source),
              let foreignPage = foreign.page(at: 0) else {
            preconditionFailure("The PDF action test needs two documents")
        }
        let view = ReaderPDFNavigationView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        var followed: [PDFDestination] = []
        var opened: [URL] = []
        view.followInternalLink = { followed.append($0) }
        view.openExternalLink = { opened.append($0) }
        view.prepareNavigation {
            view.document = document
            view.autoScales = true
        }
        precondition(view.autoScales && view.scaleFactor.isFinite && view.scaleFactor > 0)
        view.applyReaderPageLayout(.singlePageContinuous)
        view.layoutDocumentView()
        view.observePositionScroll(true)
        precondition(view.positionScrollMetrics?.visibleFraction ?? 1 < 1)
        view.scrollToPositionFraction(1)
        precondition(abs((view.positionScrollMetrics?.fraction ?? 0) - 1) < 0.01)
        view.scrollToPositionFraction(0)
        precondition(abs(view.positionScrollMetrics?.fraction ?? 1) < 0.01)
        view.observePositionScroll(false)
        guard let didClickLink = view.delegate?.pdfViewWillClick(onLink:with:) else {
            preconditionFailure("The PDF view must handle URL link clicks")
        }
        let local = PDFDestination(page: secondPage, at: CGPoint(x: 25, y: 40))
        view.perform(PDFActionGoTo(destination: local))
        let crossDocument = PDFDestination(page: foreignPage, at: .zero)
        view.perform(PDFActionGoTo(destination: crossDocument))
        view.go(to: crossDocument)
        precondition(followed.count == 1 && followed.first?.page === secondPage)

        let website = URL(string: "https://example.invalid/reader")!
        let plainHTTP = URL(string: "http://example.invalid/reader")!
        view.prepareNavigation {
            view.go(to: PDFDestination(page: firstPage, at: .zero))
            view.perform(PDFActionURL(url: website))
            didClickLink(view, plainHTTP)
        }
        precondition(view.currentPage === firstPage && followed.count == 1 && opened.isEmpty)

        view.perform(PDFActionURL(url: website))
        didClickLink(view, plainHTTP)
        for url in [URL(fileURLWithPath: "/reader-test.pdf"), URL(string: "mailto:reader@example.invalid")!,
                    URL(string: "synoreader://reader/index.html")!, URL(string: "https:/reader")!] {
            view.perform(PDFActionURL(url: url))
            didClickLink(view, url)
        }
        precondition(opened == [website, plainHTTP])
    }

    @MainActor
    private static func checkPDFRestoreAcrossFocusChanges(source: URL) async throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 420, height: 560)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ReaderPDFNavigationView(frame: frame)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        guard let document = PDFDocument(url: source), let second = document.page(at: 1),
              let third = document.page(at: 2) else {
            preconditionFailure("The PDF focus test needs three pages")
        }
        view.prepareNavigation {
            view.applyReaderPageLayout(.singlePage)
            view.document = document
            view.autoScales = true
        }

        var opening: ReaderPDFNavigationView.ReadingRestoreResult?
        view.restoreReadingPage(second) { opening = $0 }
        view.setReadingViewportActive(false)
        for _ in 0..<100 where opening == nil { try await Task.sleep(for: .milliseconds(20)) }
        precondition(opening == .visible && view.isReadingPageVisible(second))

        var canProceed = true
        var permissionChecks = 0
        var completions: [ReaderPDFNavigationView.ReadingRestoreResult] = []
        view.setReadingViewportActive(true)
        view.restoreReadingPage(third, canProceed: {
            permissionChecks += 1
            // Move focus after PDFKit starts displaying the target and before it confirms the jump.
            if permissionChecks == 2 {
                canProceed = false
                view.setReadingViewportActive(false)
            }
            return canProceed
        }) { completions.append($0) }
        for _ in 0..<100 where permissionChecks < 2 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(permissionChecks == 2 && completions.isEmpty && view.isRestoringReadingPage)
        precondition(view.isReadingPageVisible(third))

        canProceed = true
        view.setReadingViewportActive(true)
        for _ in 0..<100 where completions.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        precondition(completions == [.visible] && view.isReadingPageVisible(third) && !view.isRestoringReadingPage)

        view.setReadingViewportActive(false)
        view.restoreReadingPage(second, canProceed: { true }) { completions.append($0) }
        try await Task.sleep(for: .milliseconds(60))
        precondition(completions == [.visible] && view.isReadingPageVisible(third))
        view.cancelReadingRestore()
        view.setReadingViewportActive(true)
        try await Task.sleep(for: .milliseconds(60))
        precondition(completions == [.visible, .cancelled] && view.isReadingPageVisible(third))
    }

    @MainActor
    private static func checkPDFSearchRegionNavigation(in temporary: URL) async throws {
        let url = temporary.appending(path: "Search Regions.pdf")
        var paper = CGRect(x: 0, y: 0, width: 720, height: 1_100)
        guard let context = CGContext(url as CFURL, mediaBox: &paper, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let phrase = "the copper lamp"
        let font = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: phrase, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        context.beginPDFPage(nil)
        for point in [CGPoint(x: 80, y: 980), CGPoint(x: 460, y: 115)] {
            context.textPosition = point
            CTLineDraw(line, context)
        }
        context.endPDFPage()
        let scanBox = CGRect(x: 475, y: 120, width: 160, height: 25)
        context.beginPDFPage(nil)
        context.fill(scanBox)
        context.endPDFPage()
        context.closePDF()

        guard let document = PDFDocument(url: url), let textPage = document.page(at: 0),
              let scanPage = document.page(at: 1), let string = textPage.string else {
            preconditionFailure("The sample must have a text page and a scan region")
        }
        let hits = ReaderSearchText.hits(in: string, normalizedQuery: phrase, unit: 0, passage: 0, limit: 3)
        guard hits.count == 2,
              let upper = textPage.selection(for: hits[0].range)?.bounds(for: textPage),
              let lower = textPage.selection(for: hits[1].range)?.bounds(for: textPage),
              !upper.isEmpty, !lower.isEmpty else {
            preconditionFailure("The sample must have two distinct search hits")
        }
        scanPage.rotation = 90
        scanPage.setBounds(CGRect(x: 35, y: 60, width: 630, height: 1_000), for: .cropBox)

        let frame = CGRect(x: 0, y: 0, width: 420, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ReaderPDFNavigationView(frame: frame)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        view.prepareNavigation {
            view.applyReaderPageLayout(.singlePageContinuous)
            view.displayBox = .cropBox
            view.document = document
            view.autoScales = false
            view.scaleFactor = 1.5
        }
        typealias Result = ReaderPDFNavigationView.ReadingRestoreResult
        var confirmations: [Result] = []
        view.restoreReadingPage(textPage, region: upper) { confirmations.append($0) }
        for _ in 0..<100 where confirmations.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        precondition(confirmations == [.visible] && view.isReadingPageVisible(textPage, region: upper))
        precondition(view.isReadingPageVisible(textPage) && !view.isReadingPageVisible(textPage, region: lower))

        view.restoreReadingPage(textPage, region: lower) { confirmations.append($0) }
        for _ in 0..<100 where confirmations.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(confirmations == [.visible, .visible] && view.isReadingPageVisible(textPage, region: lower))
        precondition(!view.isReadingPageVisible(textPage, region: upper))
        let zoomedPages = view.visibleSpeechPages
        guard let clip = zoomedPages.first(where: { $0.index == 0 })?.region,
              let speech = ReaderPDFSpeech(document: document, recognition: [:], selection: nil, origin: .viewport(zoomedPages)) else {
            preconditionFailure("The PDFKit viewport did not supply a visible speech position")
        }
        precondition(clip.intersects(lower) && !clip.intersects(upper))
        let visiblePassage = try speech.segment(after: speech.stream().position)
        precondition(visiblePassage?.text.hasSuffix("copper lamp") == true)
        if let visiblePassage {
            let more = try speech.segment(after: visiblePassage.end)
            precondition(more == nil)
        }

        view.restoreReadingPage(textPage, region: upper) { confirmations.append($0) }
        view.restoreReadingPage(scanPage, region: scanBox) { confirmations.append($0) }
        for _ in 0..<100 where confirmations.count < 4 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(confirmations == [.visible, .visible, .cancelled, .visible])
        precondition(view.isReadingPageVisible(scanPage, region: scanBox))

        view.restoreReadingPage(textPage, region: lower) { confirmations.append($0) }
        view.cancelReadingRestore()
        try await Task.sleep(for: .milliseconds(60))
        precondition(confirmations == [.visible, .visible, .cancelled, .visible, .cancelled])
        precondition(view.isReadingPageVisible(scanPage, region: scanBox))
        try await checkPDFSearchCancellation(view, originPage: textPage, originRegion: lower,
                                             targets: [(textPage, upper), (scanPage, scanBox)])
        try await checkPDFDestinationHistory(view, page: textPage, upper: upper, lower: lower, window: window)
        try await checkPDFBookmarkAndAnnotationAnchors(view, document: document, scanRegion: scanBox,
                                                      source: url, in: temporary)
        try await checkPDFScrollPositionHandoff(source: url, in: temporary)
        try await checkCitedPDFViewport(source: url, firstLine: upper, laterLine: lower, scanRegion: scanBox)
        try await checkPDFReadingEnd(source: url)
    }

    @MainActor
    private static func checkPDFReadingEnd(source: URL) async throws {
        let frame = CGRect(x: 0, y: 0, width: 420, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ReaderPDFNavigationView(frame: frame)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        guard let document = PDFDocument(url: source), let first = document.page(at: 0), let last = document.page(at: 1) else {
            throw ReaderFailure.storage("The PDF completion fixture needs two pages.")
        }

        func show(_ page: PDFPage, mode: PDFDisplayMode, scale: CGFloat, region: CGRect? = nil) async throws {
            view.prepareNavigation {
                view.document = document
                view.displaysAsBook = false
                view.applyReaderPageLayout(mode)
                view.autoScales = false
                view.scaleFactor = scale
            }
            var result: ReaderPDFNavigationView.ReadingRestoreResult?
            view.restoreReadingPage(page, region: region) { result = $0 }
            for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(20)) }
            guard result == .visible else { throw ReaderFailure.storage("Could not show the PDF completion fixture page.") }
        }

        let corner = CGRect(x: 90, y: 920, width: 50, height: 25)
        try await show(first, mode: .twoUp, scale: 1.6, region: corner)
        precondition(!view.isReadingPageVisible(last) && !view.hasReachedReadingEnd)
        try await show(last, mode: .twoUp, scale: 1.6, region: corner)
        precondition(view.isReadingPageVisible(last) && view.hasReachedReadingEnd)
        try await show(first, mode: .twoUp, scale: 0.22)
        precondition(view.isReadingPageVisible(first) && view.isReadingPageVisible(last) && view.hasReachedReadingEnd)

        try await show(last, mode: .singlePageContinuous, scale: 1.5, region: corner)
        precondition(view.isReadingPageVisible(last) && !view.hasReachedReadingEnd)
        view.scrollToPositionFraction(1)
        view.layoutDocumentView()
        precondition(view.isReadingPageVisible(last) && view.hasReachedReadingEnd)
        view.scrollToPositionFraction(0)
        view.layoutDocumentView()
        precondition(!view.hasReachedReadingEnd)

        let increasing = ReaderPDFScrollAxis(start: -10, end: 100_000, viewport: 360)
        precondition(!increasing.isAtEnd(99_997) && increasing.isAtEnd(99_999.5) && increasing.isAtEnd(100_025))
        let decreasing = ReaderPDFScrollAxis(start: 1_000, end: 0, viewport: 360)
        precondition(!decreasing.isAtEnd(2) && decreasing.isAtEnd(0.5) && decreasing.isAtEnd(-15))
        print("PDF completion required an actually visible final page or the continuous scroll end")
    }

    @MainActor
    private static func checkPDFSearchCancellation(_ view: ReaderPDFNavigationView, originPage: PDFPage,
                                                  originRegion: CGRect, targets: [(PDFPage, CGRect)]) async throws {
        typealias Result = ReaderPDFNavigationView.ReadingRestoreResult
        let fingerprint = "canceled PDF search fixture"
        var opened: Result?
        view.restoreReadingPage(originPage, region: originRegion) { opened = $0 }
        for _ in 0..<100 where opened == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard opened == .visible, let originalScroll = view.scrollPosition(fingerprint: fingerprint) else {
            throw ReaderFailure.storage("The PDF search fixture did not capture its origin.")
        }
        let original = ReaderPDFJumpHistory.Viewport(pageID: "origin", point: view.currentDestination?.point,
                                                     scroll: originalScroll)
        for (targetPage, targetRegion) in targets {
            var checks = 0
            var abandoned: Result?
            view.restoreReadingPage(targetPage, region: targetRegion, canProceed: {
                checks += 1
                return checks == 1
            }) { abandoned = $0 }
            for _ in 0..<100 where !view.isReadingPageVisible(targetPage, region: targetRegion) {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(view.isReadingPageVisible(targetPage, region: targetRegion) && view.isRestoringReadingPage)
            precondition(abandoned == nil && !view.isReadingPageVisible(originPage, region: originRegion))

            var returned: Result?
            view.restoreReadingTarget(.history(original, page: originPage, fingerprint: fingerprint),
                                      notifyOnReplacement: false) { returned = $0 }
            for _ in 0..<100 where returned == nil { try await Task.sleep(for: .milliseconds(10)) }
            precondition(returned == .visible && abandoned == nil && !view.isRestoringReadingPage)
            precondition(view.isReadingPageVisible(originPage, region: originRegion))
            precondition(view.scrollPosition(fingerprint: fingerprint)?.isNear(originalScroll) == true)
        }
        print("Canceled PDF search restored the exact scroll position after same-page and cross-page moves without delivering the old confirmation")
    }

    @MainActor
    private static func checkCitedPDFViewport(source: URL, firstLine: CGRect, laterLine: CGRect,
                                              scanRegion: CGRect) async throws {
        guard let document = PDFDocument(url: source), let textPage = document.page(at: 0),
              let scanPage = document.page(at: 1),
              let selection = textPage.selection(for: NSRange(location: 0, length: textPage.numberOfCharacters)) else {
            preconditionFailure("The PDF citation test requires both fixture pages")
        }
        let fingerprint = String(repeating: "a", count: 64)
        let pageIDs = ReaderPDFAnchor.originalPages(count: document.pageCount)
        guard let captured = ReaderAIPDFCitation.capture(selection, in: document, fingerprint: fingerprint,
                                                        pageIDs: pageIDs)?.citation,
              let focus = ReaderAIPDFCitation.resolveViewport(captured, in: document, fingerprint: fingerprint,
                                                             pageIDs: pageIDs, displayBox: .cropBox),
              let region = focus.region else { preconditionFailure("Cannot resolve both lines of the PDF citation") }
        precondition(focus.page === textPage && region.intersects(firstLine) && !region.intersects(laterLine))

        let frame = CGRect(x: 0, y: 0, width: 420, height: 320)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func nativePDF(in view: NSView) -> ReaderPDFNavigationView? {
            if let pdf = view as? ReaderPDFNavigationView { return pdf }
            return view.subviews.lazy.compactMap(nativePDF).first
        }
        func open(_ target: ReaderAICitationTarget) async throws -> ReaderPDFNavigationView {
            let hosted = try ReaderCitedPDFView(document: document, fingerprint: fingerprint, pages: pageIDs, target: target)
            let host = NSHostingView(rootView: hosted)
            window.contentView = host
            window.orderFrontRegardless()
            for _ in 0..<100 {
                if let pdf = nativePDF(in: host), !pdf.isRestoringReadingPage { return pdf }
                try await Task.sleep(for: .milliseconds(20))
            }
            preconditionFailure("The cited PDF did not confirm its viewport")
        }

        let text = try await open(captured)
        precondition(text.isReadingPageVisible(textPage, region: firstLine))
        precondition(text.currentSelection == nil && text.highlightedSelections?.first?.string == selection.string)

        let ocr = ReaderAICitationTarget(label: "Scanned page", anchor: .pdfOCR(fingerprint: fingerprint, pageID: pageIDs[1],
                                                                              regions: [scanRegion]), text: "Scanned region")
        let scan = try await open(ocr)
        precondition(scan !== text && scan.isReadingPageVisible(scanPage, region: scanRegion) && scan.currentSelection == nil)

        let position = ReaderAICitationTarget(label: "Page location", anchor: .pdfPosition(fingerprint: fingerprint,
                                                pageID: pageIDs[0], rect: laterLine), text: "")
        let pageOnly = try await open(position)
        precondition(pageOnly !== scan && pageOnly.isReadingPageVisible(textPage, region: laterLine) && pageOnly.currentSelection == nil)
        print("Hosted read-only PDF citations confirmed the first text line, scanned region and position-only target")
    }

    @MainActor
    private static func checkPDFScrollPositionHandoff(source: URL, in temporary: URL) async throws {
        let root = temporary.appending(path: "PDF Scroll Library")
        let library = ReaderLibrary(root: root)
        let book = try await library.importBook(from: source)
        guard let document = PDFDocument(url: source), let firstPage = document.page(at: 0) else {
            preconditionFailure("The PDF handoff test needs a fresh copy of the source")
        }
        let frame = CGRect(x: 0, y: 0, width: 420, height: 360)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = ReaderPDFNavigationView(frame: frame)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        view.prepareNavigation {
            view.applyReaderPageLayout(.singlePageContinuous)
            view.document = document
            view.autoScales = false
            view.scaleFactor = 1.5
        }
        let writer = ReaderReadingPositionWriter()
        let otherWindow = ReaderReadingPositionWriter()
        let input = ReaderPDFNavigationInput()
        let pageIDs = ReaderPDFAnchor.originalPages(count: 2)
        var ownsViewport = true
        var queued: [ReaderLocation] = []
        var viewportChanges = 0

        let capture: @MainActor @Sendable () -> Void = {
            guard ownsViewport, !view.isRestoringReadingPage,
                  let location = input.captureScroll(in: view, pageIDs: pageIDs, fingerprint: book.id,
                                                     allowingMomentum: false) else { return }
            queued.append(location)
            writer.schedule(bookID: book.id, location: location) {
                _ = try? await library.savePosition(location, for: book.id, reachedEnd: false)
            }
        }
        let handoff = NotificationCenter.default.addObserver(forName: ReaderReadingPositionWriter.captureVisiblePositions,
                                                             object: nil, queue: nil) { event in
            guard event.object as? ReaderReadingPositionWriter === writer else { return }
            MainActor.assumeIsolated { capture() }
        }
        let scroll = NotificationCenter.default.addObserver(forName: ReaderPDFNavigationView.readingViewportDidChange,
                                                            object: view, queue: nil) { _ in
            MainActor.assumeIsolated {
                viewportChanges += 1
                capture()
            }
        }
        view.observePositionScroll(true)
        defer {
            view.observePositionScroll(false)
            NotificationCenter.default.removeObserver(handoff)
            NotificationCenter.default.removeObserver(scroll)
        }

        var opened: ReaderPDFNavigationView.ReadingRestoreResult?
        view.restoreReadingPage(firstPage) { opened = $0 }
        for _ in 0..<100 where opened == nil { try await Task.sleep(for: .milliseconds(20)) }
        precondition(opened == .visible)
        guard let start = view.readingScrollPosition(fingerprint: book.id),
              let startingPoint = view.readingPagePoint(on: firstPage) else {
            preconditionFailure("The PDF handoff test requires a laid-out first page")
        }
        input.begin(at: start)
        view.scaleFactor = 1.7
        view.scrollToPositionFraction(0.03)
        let zoomed = view.readingScrollPosition(fingerprint: book.id)
        precondition(zoomed != nil && !input.canReportPageChange(at: zoomed, allowingMomentum: false))
        writer.captureVisibleReadingPositions()
        precondition(queued.isEmpty, "A geometry change alone is not reading navigation")

        input.begin(at: view.readingScrollPosition(fingerprint: book.id))
        view.scrollToPositionFraction(0.12)
        otherWindow.captureVisibleReadingPositions()
        precondition(queued.isEmpty)
        let changesBeforeSwitch = viewportChanges
        writer.captureVisibleReadingPositions()
        ownsViewport = false
        precondition(queued.count == 1 && queued[0].pdfPageID == pageIDs[0])
        guard let savedPoint = queued[0].pdfPagePoint else { preconditionFailure("No PDF scroll anchor was captured") }
        precondition(savedPoint != startingPoint)

        view.scrollToPositionFraction(0.25)
        writer.captureVisibleReadingPositions()
        await writer.flush(bookID: book.id)
        for _ in 0..<50 where viewportChanges == changesBeforeSwitch { try await Task.sleep(for: .milliseconds(10)) }
        precondition(queued.count == 1 && viewportChanges > changesBeforeSwitch)
        let reopened = try await ReaderLibrary(root: root).readingState(for: book.id)?.book.location
        precondition(reopened == queued[0])

        input.reset()
        view.scaleFactor = 2
        guard let region = view.readingRegion(for: savedPoint, on: firstPage) else {
            preconditionFailure("Saved PDF scroll anchor is no longer addressable")
        }
        var result: ReaderPDFNavigationView.ReadingRestoreResult?
        view.restoreReadingPage(firstPage, region: region) { result = $0 }
        for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(20)) }
        precondition(result == .visible && view.isReadingPageVisible(firstPage, region: region))
    }

    @MainActor
    private static func checkPDFBookmarkAndAnnotationAnchors(_ view: ReaderPDFNavigationView, document: PDFDocument,
                                                            scanRegion: CGRect, source: URL, in temporary: URL) async throws {
        guard let scan = document.page(at: 1), let firstPage = document.page(at: 0) else {
            preconditionFailure("The bookmark test needs both fixture pages")
        }
        func restore(_ page: PDFPage, region: CGRect? = nil) async throws -> ReaderPDFNavigationView.ReadingRestoreResult? {
            var result: ReaderPDFNavigationView.ReadingRestoreResult?
            view.restoreReadingPage(page, region: region) { result = $0 }
            for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(20)) }
            return result
        }
        let initial = try await restore(scan, region: scanRegion)
        precondition(initial == .visible)
        guard let point = view.readingPagePoint(on: scan) else { preconditionFailure("Missing visible bookmark point") }
        precondition(point.displayBox == PDFDisplayBox.cropBox.rawValue)
        let originalRegion = view.readingRegion(for: point, on: scan)
        precondition(originalRegion.map { view.isReadingPageVisible(scan, region: $0) } == true)

        let root = temporary.appending(path: "PDF Bookmark Library")
        let library = ReaderLibrary(root: root)
        let book = try await library.importBook(from: source)
        let legacyID = ReaderPDFAnchor.originalID(at: 1)
        let location = ReaderLocation(pageIndex: 1, pdfPageID: legacyID, progression: 1, pdfPagePoint: point)
        let bookmark = ReaderBookmark(bookID: book.id, location: location, title: "Rotated page")
        let legacy = ReaderBookmark(bookID: book.id, location: .init(pageIndex: 1), title: "Legacy page")
        try await library.addBookmark(bookmark)
        try await library.addBookmark(legacy)
        _ = try await library.savePosition(location, for: book.id, reachedEnd: false)
        let reopened = try await ReaderLibrary(root: root).readingState(for: book.id)
        precondition(reopened?.book.location == location && reopened?.bookmarks.contains(bookmark) == true)
        precondition(reopened?.bookmarks.first(where: { $0.id == legacy.id })?.location.pdfPagePoint == nil)
        let movedPages = [legacyID, ReaderPDFAnchor.originalID(at: 0)]
        precondition(ReaderPDFAnchor.index(in: movedPages, id: legacyID, legacyIndex: location.pageIndex) == 0)
        precondition(ReaderPDFAnchor.index(in: movedPages, id: nil, legacyIndex: legacy.location.pageIndex) == 0)

        let moved = try await restore(firstPage)
        precondition(moved == .visible && !view.isReadingPageVisible(scan, region: originalRegion))
        view.scaleFactor = 2
        guard let savedPoint = reopened?.book.location?.pdfPagePoint,
              let restoredRegion = view.readingRegion(for: savedPoint, on: scan) else {
            preconditionFailure("Saved bookmark could not be resolved after scaling")
        }
        let restored = try await restore(scan, region: restoredRegion)
        precondition(restored == .visible && view.isReadingPageVisible(scan, region: restoredRegion))

        let clipped = CGRect(x: 0, y: 0, width: 20, height: 20)
        func corners(_ box: CGRect) -> [CGPoint] {
            [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
             CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.maxX, y: box.maxY)]
        }
        var mark = ReaderPDFMark(bookID: book.id, pageIndex: 1, pageID: legacyID, bounds: clipped.union(scanRegion),
                                 kind: .highlight, contents: "")
        mark.quadrilateralPoints = corners(clipped) + corners(scanRegion)
        let region = mark.navigationRegion(in: scan.bounds(for: .cropBox))
        precondition(region == scanRegion)
        let reset = try await restore(firstPage)
        precondition(reset == .visible && !view.isReadingPageVisible(scan, region: region))
        let annotation = try await restore(scan, region: region)
        precondition(annotation == .visible && view.isReadingPageVisible(scan, region: region))
        precondition(ReaderPDFAnchor.index(in: [movedPages[1]], id: mark.pageID, legacyIndex: mark.pageIndex) == nil)
        mark.quadrilateralPoints = corners(clipped)
        precondition(mark.navigationRegion(in: scan.bounds(for: .cropBox)) == nil)
        let croppedPoint = ReaderPDFPagePoint(x: clipped.midX, y: clipped.midY, displayBox: PDFDisplayBox.mediaBox.rawValue)
        precondition(view.readingRegion(for: croppedPoint, on: scan) == nil)
    }

    @MainActor
    private static func checkPDFDestinationHistory(_ view: ReaderPDFNavigationView, page: PDFPage,
                                                    upper: CGRect, lower: CGRect, window: NSWindow) async throws {
        typealias Result = ReaderPDFNavigationView.ReadingRestoreResult
        typealias Viewport = ReaderPDFJumpHistory.Viewport
        let fingerprint = "PDF navigation fixture"
        func restore(_ target: ReaderPDFNavigationView.ReadingTarget) async throws -> Result? {
            var result: Result?
            view.restoreReadingTarget(target) { result = $0 }
            for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(20)) }
            return result
        }
        func viewport(_ region: CGRect) -> Viewport {
            .init(pageID: "original-0", point: CGPoint(x: region.midX, y: region.midY),
                  scroll: view.scrollPosition(fingerprint: fingerprint))
        }

        let opened = try await restore(.page(page, region: upper))
        precondition(opened == .visible && !view.isReadingPageVisible(page, region: lower))
        let origin = viewport(upper)
        guard let originScroll = origin.scroll else { preconditionFailure("No continuous PDF viewport") }

        var history = ReaderPDFJumpHistory()
        let heading = PDFOutline()
        heading.action = PDFActionGoTo(destination: PDFDestination(page: page, at: CGPoint(x: lower.midX, y: lower.midY)))
        let root = PDFOutline()
        root.insertChild(heading, at: 0)
        page.document?.outlineRoot = root
        guard let headingDestination = heading.destination else { preconditionFailure("Missing outline destination") }
        let revealed = try await restore(.destination(headingDestination, page: page))
        precondition(revealed == .visible && view.isReadingPageVisible(page, region: lower))
        let destination = viewport(lower)
        history.record(from: origin, to: destination)
        precondition(history.target(for: .backward) == origin)

        var cancelled: Result?
        view.restoreReadingTarget(.history(origin, page: page, fingerprint: fingerprint)) { cancelled = $0 }
        view.cancelReadingRestore()
        precondition(cancelled == .cancelled && history.target(for: .backward) == origin && !history.canGoForward)
        let returned = try await restore(.history(origin, page: page, fingerprint: fingerprint))
        precondition(returned == .visible && view.isReadingPageVisible(page, region: upper))
        precondition(view.scrollPosition(fingerprint: fingerprint)?.isNear(originScroll) == true)
        precondition(history.confirm(.backward, from: destination, to: origin) && history.target(for: .forward) == destination)
        let advanced = try await restore(.history(destination, page: page, fingerprint: fingerprint))
        precondition(advanced == .visible && view.isReadingPageVisible(page, region: lower))
        precondition(history.confirm(.forward, from: origin, to: destination) && !history.canGoForward)

        let link = PDFDestination(page: page, at: CGPoint(x: kPDFDestinationUnspecifiedValue, y: upper.midY))
        link.zoom = 1.75
        view.fit(.width)
        var followed: Result?
        view.followInternalLink = { [weak view] target in
            view?.restoreReadingTarget(.destination(target, page: page)) { followed = $0 }
        }
        defer { view.followInternalLink = nil }
        view.perform(PDFActionGoTo(destination: link))
        for _ in 0..<100 where followed == nil { try await Task.sleep(for: .milliseconds(20)) }
        let upperBand = CGRect(x: 0, y: upper.minY, width: page.bounds(for: .cropBox).width, height: upper.height)
        precondition(followed == .visible && view.isReadingPageVisible(page, region: upperBand))
        precondition(view.fitMode == nil && abs(view.scaleFactor - link.zoom) < 0.001)

        window.setContentSize(CGSize(width: 480, height: 420))
        let reflowed = try await restore(.history(destination, page: page, fingerprint: fingerprint))
        precondition(reflowed == .visible && view.isReadingPageVisible(page, region: lower))
    }

    private static func checkPDFNavigation() {
        let viewport = CGSize(width: 800, height: 640)
        let tallRow = CGSize(width: 500, height: 800)
        precondition(ReaderPDFFitMode.width.factor(current: 1, row: tallRow, viewport: viewport) == 1.6)
        precondition(ReaderPDFFitMode.page.factor(current: 1, row: tallRow, viewport: viewport) == 0.8)
        let wideSpread = CGSize(width: 1_600, height: 400)
        precondition(ReaderPDFFitMode.page.factor(current: 2, row: wideSpread, viewport: viewport) == 1)
        precondition(ReaderPDFFitMode.width.factor(current: 1, row: .zero, viewport: viewport) == nil)

        let single = ReaderPDFPageStops(pageCount: 7, spread: false, cover: false)
        precondition(single.pages(at: 0.5) == 3...3 && single.pages(at: 1) == 6...6)
        let double = ReaderPDFPageStops(pageCount: 7, spread: true, cover: false)
        precondition(double.count == 4 && double.pages(containing: 3) == 2...3 && double.pages(at: 1) == 6...6)
        precondition(double.nextPage(from: 3, forward: true) == 4 && double.nextPage(from: 6, forward: true) == nil)
        let book = ReaderPDFPageStops(pageCount: 8, spread: true, cover: true)
        precondition(book.pages(at: 0) == 0...0 && book.pages(containing: 4) == 3...4)
        precondition(book.pages(at: book.fraction(for: 4)) == 3...4 && book.pages(at: 1) == 7...7)
        precondition(book.pages(at: .nan) == nil)
        let oriented = ReaderPDFScrollAxis(start: 1000, end: 0, viewport: 250)
        precondition(oriented.visibleFraction == 0.2 && oriented.position(from: 250) == 0.75)
        precondition(oriented.offset(at: 0.25) == 750 && oriented.position(from: 1050) == 0)
        let inset = ReaderPDFScrollAxis(start: -12, end: 888, viewport: 300)
        precondition(inset.offset(at: 0.5) == 438 && inset.position(from: 888) == 1)
        precondition(ReaderPDFScrollAxis(start: 0, end: 0, viewport: 300).offset(at: 1) == nil)
        let track = ReaderPDFPositionTrack(height: 400, visibleFraction: 0.25)
        let grab = track.grab(at: 164, fraction: 0.5)
        precondition(track.thumb == 100 && grab == 14 && track.fraction(at: 164, grabOffset: grab) == 0.5)
        precondition(track.fraction(at: 550, grabOffset: grab) == 1 && track.grab(at: 20, fraction: 0.5) == 50)

        let labels: [String?] = ["cover", "1", "iv", "1", nil]
        precondition(ReaderPDFPageLookup.resolve(" iv ", labels: labels) == .page(2))
        precondition(ReaderPDFPageLookup.resolve("1", labels: labels) == .matches([1, 3]))
        precondition(ReaderPDFPageLookup.resolve("1", labels: labels, physicalOnly: true) == .page(0))
        precondition(ReaderPDFPageLookup.resolve("5", labels: labels) == .page(4))
        precondition(ReaderPDFPageLookup.resolve("0", labels: labels) == .invalid)
        precondition(ReaderPDFPageLookup.resolve("99", labels: labels) == .invalid)
        precondition(ReaderPDFPageLookup.resolve("iv", labels: labels, physicalOnly: true) == .invalid)

        let first = ReaderPDFJumpHistory.Viewport(pageID: "original-0", point: CGPoint(x: 16, y: 120))
        let destination = ReaderPDFJumpHistory.Viewport(pageID: "original-3", point: CGPoint(x: 28, y: 65))
        let next = ReaderPDFJumpHistory.Viewport(pageID: "original-4", point: nil)
        let movedOnPage = ReaderPDFJumpHistory.Viewport(pageID: "original-0", point: CGPoint(x: 16, y: 180))
        var history = ReaderPDFJumpHistory()
        history.record(from: first, to: first)
        precondition(!history.canGoBack)
        history.record(from: first, to: movedOnPage)
        precondition(history.target(for: .backward) == first)
        precondition(history.confirm(.backward, from: movedOnPage, to: first))
        precondition(history.canGoForward)
        history.record(from: first, to: destination)
        precondition(!history.canGoForward)
        history.record(from: destination, to: next)
        history.retainPages([next.pageID, first.pageID])
        precondition(!history.confirm(.backward, from: next, to: destination))
        precondition(history.target(for: .backward) == first && history.confirm(.backward, from: next, to: first))
        precondition(!history.canGoBack && history.target(for: .forward) == next)
        precondition(history.confirm(.forward, from: first, to: next))

        let top = ReaderPDFJumpHistory.Viewport.ScrollPosition(
            offset: .zero, size: viewport, scale: 1.5, layout: .singlePageContinuous, fingerprint: "history")
        let lower = ReaderPDFJumpHistory.Viewport.ScrollPosition(
            offset: CGPoint(x: 12, y: 94), size: CGSize(width: viewport.width, height: viewport.height.nextUp),
            scale: 1.5, layout: .singlePageContinuous, fingerprint: "history")
        precondition(top.hasSameGeometry(as: lower))
        let samePageOrigin = ReaderPDFJumpHistory.Viewport(pageID: first.pageID, point: nil, scroll: top)
        let samePageDestination = ReaderPDFJumpHistory.Viewport(pageID: first.pageID, point: nil, scroll: lower)
        history.record(from: samePageOrigin, to: samePageDestination)
        precondition(history.target(for: .backward) == samePageOrigin)
    }

    @MainActor
    private static func checkReadingPositionWriter(root: URL) async throws {
        let writer = ReaderReadingPositionWriter()
        let revisions = ReaderPDFRevisionWrites()
        precondition(revisions.begin("one") && revisions.contains("one"))
        precondition(!revisions.begin("one") && revisions.begin("two"))
        revisions.end("one")
        precondition(revisions.begin("one") && revisions.contains("two"))

        let library = ReaderLibrary(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let a = root.appending(path: "First.pdf")
        let b = root.appending(path: "Second.pdf")
        try makePDF(a, pages: 5)
        try makePDF(b, pages: 6)
        let first = try await library.importBook(from: a)
        let second = try await library.importBook(from: b)
        var writes: [Int] = []
        func navigate(_ book: ReaderBook, to index: Int) {
            let location = ReaderLocation(pageIndex: index)
            writer.schedule(bookID: book.id, location: location) {
                _ = try? await library.savePosition(location, for: book.id, reachedEnd: false)
                writes.append(index)
            }
        }
        navigate(first, to: 1)
        navigate(second, to: 2)
        navigate(first, to: 3)
        for _ in 0..<30 where writes.count < 2 { try await Task.sleep(for: .milliseconds(35)) }
        precondition(Set(writes) == [2, 3])
        let books = try await library.snapshot().books
        precondition(books.first(where: { $0.id == first.id })?.location?.pageIndex == 3)
        precondition(books.first(where: { $0.id == second.id })?.location?.pageIndex == 2)

        let current = books.first(where: { $0.id == first.id })!
        let location = current.location!
        try await library.setStatus(.wantToRead, for: first.id)
        let marked = try await library.snapshot().books.first(where: { $0.id == first.id })!
        let before = ReaderStatusObservation(manualRevision: current.manualStatusRevision)
        let after = ReaderStatusObservation(manualRevision: marked.manualStatusRevision)
        var observations: [ReaderStatusObservation] = []
        for status in [before, after] {
            writer.schedule(bookID: first.id, location: location, statusObservation: status) {
                _ = try? await library.savePosition(location, for: first.id, reachedEnd: false, observingStatus: status)
                observations.append(status)
            }
        }
        for _ in 0..<30 where observations.isEmpty { try await Task.sleep(for: .milliseconds(35)) }
        let advanced = try await library.snapshot().books.first(where: { $0.id == first.id })!
        precondition(observations == [after] && advanced.status == .reading)
        precondition(advanced.primaryPosition == current.primaryPosition)

        writes.removeAll()
        navigate(first, to: 1)
        navigate(first, to: 4)
        navigate(second, to: 5)
        await writer.flush(bookID: first.id)
        let reopening = try await ReaderLibrary(root: root).snapshot().books
        precondition(reopening.first(where: { $0.id == first.id })?.location?.pageIndex == 4)
        async let closingWindow: Void = writer.flush()
        async let leavingForeground: Void = writer.flush()
        _ = await (closingWindow, leavingForeground)
        precondition(writes == [4, 5])
        let persisted = try await ReaderLibrary(root: root).snapshot().books
        precondition(persisted.first(where: { $0.id == second.id })?.location?.pageIndex == 5)

        navigate(first, to: 0)
        writer.cancelPending()
        await writer.flush()
        precondition(writes == [4, 5])

        // Hold an in-flight write while the same book turns again and another book flushes.
        writes.removeAll()
        let (started, start) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let firstTurn = ReaderLocation(pageIndex: 0)
        writer.schedule(bookID: first.id, location: firstTurn) {
            start.yield(())
            start.finish()
            for await _ in released { break }
            let saved = try? await library.savePosition(firstTurn, for: first.id, reachedEnd: false)
            precondition(saved?.location == firstTurn)
            writes.append(0)
        }
        let inFlight = Task { await writer.flush(bookID: first.id) }
        for await _ in started { break }
        navigate(first, to: 1)
        navigate(first, to: 2)
        navigate(second, to: 3)
        await writer.flush(bookID: second.id)
        precondition(writes == [3] && writer.hasPendingWrites)
        release.yield(())
        release.finish()
        await inFlight.value
        precondition(writes == [3, 0, 2] && !writer.hasPendingWrites)
        let afterOverlap = try await ReaderLibrary(root: root).snapshot().books
        precondition(afterOverlap.first(where: { $0.id == first.id })?.location?.pageIndex == 2)
        print("A reading-position flush drained replacement turns that arrived during an in-flight commit")

        let (oldAccountStarted, startOldAccount) = AsyncStream<Void>.makeStream()
        var releaseOldAccount: CheckedContinuation<Void, Never>?
        writer.schedule(bookID: first.id, location: .init(pageIndex: 1)) {
            await withCheckedContinuation { continuation in
                releaseOldAccount = continuation
                startOldAccount.yield(())
                startOldAccount.finish()
            }
        }
        let oldFlush = Task { await writer.flush() }
        for await _ in oldAccountStarted { break }
        writer.cancelPending()
        navigate(first, to: 3)
        releaseOldAccount?.resume()
        await oldFlush.value
        precondition(writes == [3, 0, 2] && writer.hasPendingWrites)
        await writer.flush(bookID: first.id)
        precondition(writes == [3, 0, 2, 3] && !writer.hasPendingWrites)

        let publication = try makeEPUB(in: root, name: "Reading checkpoints",
                                       chapterMarkup: "<html><body><p>First visible line</p><p>Latest visible line</p></body></html>")
        let package = try ReaderEPUBPackage(file: publication)
        let chapter = try package.chapter(at: 0)
        let ebook = try await library.importBook(from: publication)
        let latestOffset = (chapter.text.string as NSString).range(of: "Latest visible line").location
        precondition(latestOffset != NSNotFound)
        guard let firstLine = ReaderEPUBAnchor.location(in: chapter, range: 0..<0, revision: ebook.id,
                                                        spineID: package.spine[0].resource.id, sectionCount: package.spine.count),
              let latestLine = ReaderEPUBAnchor.location(in: chapter, range: latestOffset..<latestOffset, revision: ebook.id,
                                                         spineID: package.spine[0].resource.id, sectionCount: package.spine.count) else {
            preconditionFailure("Expected source anchors for both ebook lines")
        }
        precondition(firstLine.resource == latestLine.resource && firstLine.selector != latestLine.selector)
        var ebookWrites: [ReaderLocation] = []
        for line in [firstLine, latestLine] {
            writer.schedule(bookID: ebook.id, location: line) {
                _ = try? await library.savePosition(line, for: ebook.id, reachedEnd: false)
                ebookWrites.append(line)
            }
        }
        await writer.flush(bookID: ebook.id)
        let reopenedBook = try await ReaderLibrary(root: root).snapshot().books.first { $0.id == ebook.id }
        precondition(ebookWrites == [latestLine] && reopenedBook?.location == latestLine)
        print("Reading position flush preserved the latest line in the same ebook chapter")

        // Reaching the end remains a distinct action when the visible anchor stays the same.
        let lastPage = ReaderLocation(pageIndex: 4)
        navigate(first, to: 4)
        writer.schedule(bookID: first.id, location: lastPage, reachedEnd: true) {
            _ = try? await library.savePosition(lastPage, for: first.id, reachedEnd: true)
        }
        await writer.flush(bookID: first.id)
        let finished = try await library.snapshot().books.first { $0.id == first.id }
        precondition(finished?.status == .finished && finished?.location == lastPage)
    }

    @MainActor
    private static func checkPDFAnnotations(_ library: ReaderLibrary, book: ReaderBook, original: URL) async throws {
        let crop = CGRect(x: 30, y: 64, width: 200, height: 180)
        let inkPath = [CGPoint(x: 19, y: 70), CGPoint(x: 75, y: 100), CGPoint(x: 115, y: 70)]
        let ink = ReaderPDFStrokeGeometry.ink([inkPath], in: crop)!
        precondition(ink.paths.first?.first == CGPoint(x: crop.minX, y: 70))
        precondition(ink.bounds == CGRect(x: 30, y: 67, width: 88, height: 36))
        precondition(ReaderPDFStrokeGeometry.ink([[inkPath[0]]], in: crop) == nil)
        let signaturePaths = [[CGPoint(x: 120, y: 50), CGPoint(x: 141, y: 67), CGPoint(x: 155, y: 50)],
                              [CGPoint(x: 146, y: 52), CGPoint(x: 169, y: 54)]]
        let viewport = CGRect(x: 24, y: 82, width: 88, height: 34)
        let fitted = ReaderPDFStrokeGeometry.fit(signaturePaths, inside: viewport)!
        let fittedBounds = ReaderPDFStrokeGeometry.bounds(of: fitted)
        precondition(fitted.count == signaturePaths.count && viewport.contains(fittedBounds))
        let inputs: [(ReaderPDFMark.Kind, CGRect, [[CGPoint]]?, String)] = [
            (.ink, ink.bounds, ink.paths, ""),
            (.signature, CGRect(x: 117, y: 47, width: 55, height: 23), signaturePaths, ""),
            (.arrow, CGRect(x: 30, y: 111, width: 100, height: 24), [[.init(x: 40, y: 117), .init(x: 120, y: 123)]], ""),
            (.ellipse, CGRect(x: 145, y: 100, width: 35, height: 28), nil, ""),
            (.rectangle, CGRect(x: 145, y: 151, width: 34, height: 32), nil, ""),
            (.textBox, CGRect(x: 28, y: 170, width: 110, height: 28), nil, "Research 研究笔记"),
        ]
        let marks = inputs.map { kind, bounds, paths, text in
            let fontSize = kind == .textBox ? ReaderPDFAnnotations.textSize(for: text, in: bounds) : nil
            if kind == .textBox { precondition(fontSize != nil) }
            return ReaderPDFMark(bookID: book.id, pageIndex: 0, pageID: "original-0", bounds: bounds, kind: kind,
                                 contents: text, color: kind == .signature ? .black : .red, paths: paths,
                                 fontSize: fontSize)
        }
        let edits = marks.map { ReaderPDFMarkEdit(before: nil, after: $0) }
        try await library.applyPDFMarkEdits(edits, for: book.id)
        for mark in marks { try ReaderCloudMerge.decode(remote(mark, kind: .pdfMark, id: mark.id, version: "drawing").change) }
        try await library.applyPDFMarkEdits(edits.reversed().map(\.inverse), for: book.id)
        let undone = try await library.pdfMarks(for: book.id)
        precondition(undone.isEmpty)
        try await library.applyPDFMarkEdits(edits, for: book.id)

        var edited = marks[0]
        edited.color = .blue
        try await library.applyPDFMarkEdits([ReaderPDFMarkEdit(before: marks[0], after: edited)], for: book.id)
        do {
            try await library.applyPDFMarkEdits(edits.reversed().map(\.inverse), for: book.id)
            preconditionFailure("Undo erased an annotation changed in another window")
        } catch ReaderFailure.pdfMarkChanged {}
        let afterConflict = try await library.pdfMarks(for: book.id)
        precondition(afterConflict.count == marks.count && afterConflict.contains(edited))

        let originalBytes = try Data(contentsOf: original)
        guard let pdf = PDFDocument(data: originalBytes), let page = pdf.page(at: 0) else {
            preconditionFailure("Could not open annotation PDF fixture")
        }
        for mark in marks {
            guard let annotation = ReaderPDFAnnotations.annotation(for: mark) else { preconditionFailure("Missing annotation") }
            page.addAnnotation(annotation)
        }
        guard let representation = pdf.dataRepresentation() else { preconditionFailure("Could not export PDF") }
        let copy = ReaderPDFExportData.normalized(representation)
        precondition(copy.starts(with: representation))
        guard let exported = PDFDocument(data: copy), let exportedPage = exported.page(at: 0)
        else { preconditionFailure("Could not reopen annotated PDF copy") }
        precondition(exported.pageCount == pdf.pageCount)
        let nativeTypes: [PDFAnnotationSubtype] = [.ink, .ink, .line, .circle, .square, .freeText]
        for (mark, subtype) in zip(marks, nativeTypes) {
            guard let annotation = exportedPage.annotations.first(where: { $0.value(forAnnotationKey: .name) as? String == mark.id })
            else { preconditionFailure("Native annotation was not exported") }
            precondition(annotation.type == subtype.rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                         "Native subtype \(String(describing: annotation.type)) differs from \(subtype.rawValue)")
            precondition(annotation.bounds == mark.bounds, "\(mark.kind) exported at \(annotation.bounds), expected \(mark.bounds)")
            if mark.kind == .signature { precondition(annotation.paths?.count == 2) }
            if mark.kind == .textBox { precondition(annotation.contents == mark.contents) }
        }
        guard let flatRepresentation = pdf.dataRepresentation(options: [PDFDocumentWriteOption.burnInAnnotationsOption: true])
        else { preconditionFailure("Could not flatten PDF copy") }
        let flattened = ReaderPDFExportData.normalized(flatRepresentation)
        guard let flat = PDFDocument(data: flattened), let flatPage = flat.page(at: 0),
              let graphicsPage = flatPage.pageRef else { preconditionFailure("Could not reopen flattened PDF copy") }
        precondition(flatPage.annotations.isEmpty)
        precondition(hasRedStroke(near: CGPoint(x: 75, y: 100), on: graphicsPage), "Flattened freehand stroke was missing")
        let unchanged = try Data(contentsOf: original) == originalBytes
        precondition(unchanged)
    }

    private static func checkNativeAnnotationImport(in directory: URL) async throws {
        let url = directory.appending(path: "Native Annotations.pdf")
        try makePDF(url, pages: 2)
        guard let fixture = PDFDocument(url: url), let page = fixture.page(at: 0) else {
            preconditionFailure("Could not open native annotation fixture")
        }
        for (index, name) in ["unique-note", "repeated", "repeated", nil].enumerated() {
            let note = PDFAnnotation(bounds: CGRect(x: 20 + index * 30, y: 200, width: 22, height: 22),
                                     forType: .text, withProperties: nil)
            note.contents = "Original note \(index)"
            note.userName = "Fixture Author"
            if let name { _ = note.setValue(name, forAnnotationKey: .name) }
            page.addAnnotation(note)
        }
        let highlight = PDFAnnotation(bounds: CGRect(x: 20, y: 100, width: 120, height: 14),
                                      forType: .highlight, withProperties: nil)
        let quad = [CGPoint(x: 3, y: 13), CGPoint(x: 117, y: 13), CGPoint(x: 3, y: 1), CGPoint(x: 117, y: 1)]
        highlight.quadrilateralPoints = quad.map { NSValue(point: $0) }
        highlight.color = .systemPink
        page.addAnnotation(highlight)
        let field = PDFAnnotation(bounds: CGRect(x: 20, y: 35, width: 120, height: 22),
                                  forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "FixtureField"
        field.widgetStringValue = "Form value"
        page.addAnnotation(field)
        let lockedNote = PDFAnnotation(bounds: CGRect(x: 150, y: 150, width: 20, height: 20),
                                       forType: .text, withProperties: nil)
        lockedNote.contents = "Locked original"
        _ = lockedNote.setValue(NSNumber(value: 128), forAnnotationKey: .flags)
        page.addAnnotation(lockedNote)
        precondition(fixture.write(to: url))
        let sourceBytes = try Data(contentsOf: url)

        let root = directory.appending(path: "Native Annotation Library")
        let library = ReaderLibrary(root: root)
        let replica = ReaderLibrary(root: directory.appending(path: "Native Annotation Replica"))
        let book = try await library.importBook(from: url)
        let replicaBook = try await replica.importBook(from: url)
        let imported = try await library.pdfMarks(for: book.id)
        let copied = try await replica.pdfMarks(for: replicaBook.id)
        precondition(book.nativePDFAnnotationVersion == ReaderPDFAnnotations.originalVersion)
        precondition(imported.count == 5 && Set(imported.map(\.id)).count == 5 && Set(imported.map(\.id)) == Set(copied.map(\.id)),
                     "Imports must identify named, unnamed and duplicate-name annotations identically")
        for mark in imported {
            try ReaderCloudMerge.decode(remote(mark, kind: .pdfMark, id: mark.id, version: "import").change)
        }
        guard let deleted = imported.first(where: { $0.contents == "Original note 0" }),
              let initial = imported.first(where: { $0.contents == "Original note 1" }),
              let markup = imported.first(where: { $0.kind == .highlight }) else {
            preconditionFailure("Missing adopted original annotations")
        }
        let localQuad = ReaderPDFAnnotations.annotation(for: markup)?.quadrilateralPoints?.map(\.pointValue)
        precondition(localQuad == quad && initial.nativeStyle?.author == "Fixture Author")
        var edited = initial
        edited.contents = "Edited after import"
        try await library.applyPDFMarkEdits([.init(before: deleted, after: nil), .init(before: initial, after: edited)],
                                            for: book.id)
        let reopened = ReaderLibrary(root: root)
        let reimported = try await reopened.importBook(from: url)
        let current = try await reopened.pdfMarks(for: reimported.id)
        precondition(current.count == 4 && current.contains(edited) && !current.contains { $0.id == deleted.id })

        // Older clients can update metadata without knowing that the native annotations were already adopted.
        let outbox = try await reopened.pendingCloudChanges()
        guard let bookChange = outbox.first(where: { $0.kind == .book && $0.id == book.id }) else {
            preconditionFailure("The adoption marker must be available for sync")
        }
        _ = try await reopened.prepareCloudUpload(for: bookChange)
        try await reopened.acknowledgeCloudChange(bookChange, systemFields: Data([1]))
        var oldClient = reimported
        oldClient.nativePDFAnnotationVersion = nil
        oldClient.title = "Renamed by an older client"
        try await reopened.resolveCloudConflict(remote(oldClient, kind: .book, id: book.id, version: "old-client"))
        let merged = try await reopened.snapshot()
        let mergedBook = merged.books.first { $0.id == book.id }
        precondition(mergedBook?.nativePDFAnnotationVersion == reimported.nativePDFAnnotationVersion)
        precondition(mergedBook?.title == oldClient.title)

        let archive = try await ReaderBackupArchive.create(from: reopened.freezeBackup())
        let contents = try ReaderBackupArchive.read(archive.url)
        let catalog = try contents.catalog.restoring(generations: [book.id: 1])
        let rebased = try catalog.records.filter { $0.kind == .pdfMark }.map {
            try JSONDecoder().decode(ReaderPDFMark.self, from: $0.payload)
        }
        precondition(rebased.count == current.count && rebased.allSatisfy {
            $0.libraryGeneration == 1 && $0.hasValidNativeIdentity
        })

        let original = try await reopened.file(for: reimported)
        let installedBytes = try Data(contentsOf: original)
        precondition(installedBytes == sourceBytes)
        guard let rendered = PDFDocument(url: original), let renderedPage = rendered.page(at: 0) else {
            preconditionFailure("Could not reopen managed PDF original")
        }
        let ids = ReaderPDFAnchor.originalPages(count: 2)
        ReaderPDFAnnotations.removeOriginals(from: rendered, pages: ids, scope: reimported.generation)
        precondition(renderedPage.annotations.contains { $0.fieldName == "FixtureField" })
        precondition(renderedPage.annotations.contains { $0.contents == "Locked original" })
        for mark in current {
            guard let annotation = ReaderPDFAnnotations.annotation(for: mark) else {
                preconditionFailure("Could not recreate adopted annotation")
            }
            renderedPage.addAnnotation(annotation)
        }
        guard let exportedBytes = rendered.dataRepresentation(),
              let exported = PDFDocument(data: exportedBytes), let exportedPage = exported.page(at: 0) else {
            preconditionFailure("Could not reopen native annotation export")
        }
        let exportedIDs = exportedPage.annotations.compactMap { $0.value(forAnnotationKey: .name) as? String }
        precondition(exportedIDs.count == current.count && Set(exportedIDs) == Set(current.map(\.id)))
        precondition(!exportedPage.annotations.contains { $0.contents == deleted.contents || $0.contents == initial.contents })
        precondition(exportedPage.annotations.contains { $0.contents == edited.contents })

        guard let legacy = PDFDocument(data: sourceBytes), let reference = PDFDocument(data: sourceBytes) else {
            preconditionFailure("Could not open legacy PDF revision fixture")
        }
        let reordered = try ReaderPDFEditing.apply(.move([ids[0]], .later), document: legacy, pageIDs: ids)
        ReaderPDFAnnotations.removeOriginals(from: legacy, pages: reordered, scope: reimported.generation, original: reference)
        precondition(legacy.page(at: 1)?.annotations.allSatisfy {
            $0.fieldName == "FixtureField" || $0.contents == "Locked original"
        } == true)
    }

    private static func checkPDFAnnotationSnapshots(in directory: URL, original: URL) async throws {
        let root = directory.appending(path: "Annotation Snapshot Author")
        let author = ReaderLibrary(root: root)
        let book = try await author.importBook(from: original)
        let pages = ReaderPDFAnchor.originalPages(count: 2)
        let rect = CGRect(x: 30, y: 80, width: 18, height: 18)
        let initial = ReaderPDFMark(bookID: book.id, pageIndex: 0, pageID: pages[0],
                                    bounds: rect, kind: .note, contents: "Earlier text")
        let retained = ReaderPDFMark(bookID: book.id, pageIndex: 1, pageID: pages[1],
                                     bounds: rect, kind: .note, contents: "Retained text")
        try await author.addPDFMarks([initial, retained])
        let originalChanges = try await author.pendingCloudChanges()
        guard let earlier = originalChanges.first(where: { $0.id == initial.id }),
              let retainedChange = originalChanges.first(where: { $0.id == retained.id }) else {
            preconditionFailure("Missing original annotation operations")
        }
        var updated = initial
        updated.contents = "Snapshot text"
        try await author.applyPDFMarkEdits([.init(before: initial, after: updated)], for: book.id)
        let editedChanges = try await author.pendingCloudChanges()
        guard let edited = editedChanges.first(where: { $0.id == initial.id }) else {
            preconditionFailure("Missing updated annotation operation")
        }
        let pending = try await author.queuePDFEdit(.move([pages[0]], .later), input: original, inserted: nil,
                                                    scope: book.generation, expectedParent: nil, pages: pages)
        try await author.applyPDFMarkEdits([.init(before: updated, after: nil)], for: book.id)
        let restarted = ReaderLibrary(root: root)
        let committed = try await restarted.commitPDFEdit(pending).revision
        let manifest = committed.embeddedAnnotations ?? []
        precondition(committed.pages == Array(pages.reversed()))
        precondition(manifest.count == 2 && manifest.first { $0.id == updated.id }?.version == edited.version)
        let url = try await restarted.file(for: committed)
        guard let pdf = PDFDocument(url: url) else { preconditionFailure("Missing prepared file") }
        let baked = ReaderPDFAnnotations.detachSnapshot(manifest, from: pdf, pages: committed.pages)
        precondition(baked[updated.id]?.contents == updated.contents && baked[retained.id]?.contents == retained.contents)
        precondition(pdf.page(at: 1)?.annotations.allSatisfy { $0.contents != updated.contents } == true)
        let afterDelete = try await restarted.pendingCloudChanges()
        guard let deletion = afterDelete.first(where: { $0.id == initial.id && $0.payload == nil }) else {
            preconditionFailure("Missing deletion operation")
        }
        var selected = book
        selected.pdfRevisionID = committed.id
        let catalog = try [
            remote(selected, kind: .book, id: book.id, version: "book-with-snapshot"),
            remote(committed, kind: .pdfRevision, id: committed.id, version: "snapshot"),
        ]
        let concurrent = ReaderLibrary(root: directory.appending(path: "Annotation Concurrent Delete"))
        try await concurrent.stageCloudChanges(catalog + [.init(change: earlier, systemFields: Data([1]))])
        _ = try await concurrent.advanceCloudCheckpoint("owner", to: Data([1]))
        try await concurrent.applyPDFMarkEdits([.init(before: initial, after: nil)], for: book.id)
        let newer = try ReaderPDFAnnotationVersion.next(after: [edited.version])
        try await concurrent.resolveCloudConflict(remote(updated, kind: .pdfMark, id: updated.id, version: newer))
        let competing = try await concurrent.pendingCloudChanges()
        let deletionAfterConflict = competing.first { $0.id == updated.id && $0.payload == nil }
        precondition((deletionAfterConflict.flatMap { ReaderPDFAnnotationVersion.counter(of: $0.version) } ?? 0)
                     > (ReaderPDFAnnotationVersion.counter(of: newer) ?? 0))
        func verifyExport(_ presentation: ReaderPDFAnnotationPresentation, from source: URL,
                          expectedFirst: String?) throws {
            guard let document = PDFDocument(url: source) else { throw ReaderFailure.unsupportedPDFEdit }
            let detached = ReaderPDFAnnotations.detachSnapshot(manifest, from: document, pages: committed.pages)
            let provisional = manifest.filter { presentation.waitingFor.contains($0.id) }
            for item in provisional {
                let index = committed.pages.firstIndex(of: item.pageID)!
                document.page(at: index)?.addAnnotation(detached[item.id]!)
            }
            for mark in presentation.marks {
                let index = ReaderPDFAnchor.index(in: committed.pages, id: mark.pageID, legacyIndex: mark.pageIndex)!
                document.page(at: index)?.addAnnotation(ReaderPDFAnnotations.annotation(for: mark)!)
            }
            let field = PDFAnnotation(bounds: CGRect(x: 80, y: 120, width: 100, height: 16), forType: .widget, withProperties: nil)
            field.widgetFieldType = .text
            field.fieldName = "SnapshotExportValue"
            field.widgetStringValue = "Current form text"
            document.page(at: 0)?.addAnnotation(field)
            let bytes = try ReaderPDFAnnotations.committedRepresentation(of: document, pages: committed.pages,
                provisional: provisional, replacingWith: presentation.committedWhileWaiting, formSource: source)
            guard let exported = PDFDocument(data: bytes), let first = exported.page(at: 0), let second = exported.page(at: 1) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            precondition(first.annotations.filter { $0.contents == retained.contents }.count == 1)
            precondition(first.annotations.first { $0.fieldName == field.fieldName }?.widgetStringValue == field.widgetStringValue)
            precondition(second.annotations.compactMap(\.contents) == (expectedFirst.map { [$0] } ?? []))
            let live = document.page(at: 1)!.annotations
            if let entry = provisional.first, let temporary = detached[entry.id] {
                precondition(live.count == 1 && live.first === temporary && temporary.contents == updated.contents)
                let wrongPage = ReaderPDFEmbeddedAnnotation(id: entry.id, pageID: committed.pages[0], version: entry.version)
                do {
                    _ = try ReaderPDFAnnotations.committedRepresentation(of: document, pages: committed.pages,
                        provisional: [wrongPage], replacingWith: presentation.committedWhileWaiting, formSource: source)
                    preconditionFailure("A provisional annotation manifest with the wrong page was exported")
                } catch ReaderFailure.unsupportedPDFEdit {}
                precondition(document.page(at: 1)?.annotations.first === temporary)
            }
        }

        for deletionFirst in [false, true] {
            let peerRoot = directory.appending(path: "Annotation Snapshot Peer \(deletionFirst)")
            let peer = ReaderLibrary(root: peerRoot)
            let firstChange = deletionFirst ? deletion : earlier
            try await peer.stageCloudChanges([.init(change: firstChange, systemFields: Data([1]))])
            _ = try await peer.advanceCloudCheckpoint("owner", to: Data([1]))
            try await peer.stageCloudChanges(catalog + [.init(change: retainedChange, systemFields: Data([2]))])
            _ = try await peer.advanceCloudCheckpoint("owner", to: Data([2]))
            let installed = try await peer.installCloudRevision(url, for: committed)
            var presentation = try await peer.pdfAnnotationPresentation(for: book.generation, embedded: manifest)
            precondition(presentation.marks == [retained])
            precondition(presentation.waitingFor == (deletionFirst ? [] : [updated.id]))
            precondition(presentation.committedWhileWaiting == (deletionFirst ? [] : [initial]))
            try verifyExport(presentation, from: installed, expectedFirst: deletionFirst ? nil : initial.contents)
            try await peer.stageCloudChanges([.init(change: edited, systemFields: Data([3]))])
            _ = try await peer.advanceCloudCheckpoint("owner", to: Data([3]))
            presentation = try await peer.pdfAnnotationPresentation(for: book.generation, embedded: manifest)
            precondition(presentation.waitingFor.isEmpty)
            precondition(Set(presentation.marks.map(\.id)) == (deletionFirst ? [retained.id] : [updated.id, retained.id]))
            precondition(presentation.committedWhileWaiting.isEmpty)
            try verifyExport(presentation, from: installed, expectedFirst: deletionFirst ? nil : updated.contents)
            try await peer.stageCloudChanges([.init(change: deletion, systemFields: Data([4])),
                                              .init(change: earlier, systemFields: Data([5]))])
            _ = try await peer.advanceCloudCheckpoint("owner", to: Data([4]))
            presentation = try await peer.pdfAnnotationPresentation(for: book.generation, embedded: manifest)
            precondition(presentation.marks == [retained] && presentation.waitingFor.isEmpty)
            try verifyExport(presentation, from: installed, expectedFirst: nil)
        }

        let snapshotFirst = ReaderLibrary(root: directory.appending(path: "Annotation Snapshot Before Records"))
        try await snapshotFirst.stageCloudChanges(catalog + [.init(change: retainedChange, systemFields: Data([1]))])
        _ = try await snapshotFirst.advanceCloudCheckpoint("owner", to: Data([1]))
        let initialSnapshot = try await snapshotFirst.installCloudRevision(url, for: committed)
        let waiting = try await snapshotFirst.pdfAnnotationPresentation(for: book.generation, embedded: manifest)
        precondition(waiting.waitingFor == [updated.id] && waiting.committedWhileWaiting.isEmpty)
        try verifyExport(waiting, from: initialSnapshot, expectedFirst: nil)

        let archive = try await ReaderBackupArchive.create(from: restarted.freezeBackup())
        let contents = try ReaderBackupArchive.read(archive.url)
        precondition(contents.catalog.records.contains { $0.id == updated.id && $0.annotationDeleted == true })
        let restored = ReaderLibrary(root: directory.appending(path: "Restored Annotation Snapshot"))
        let preview = try await restored.previewRestore(contents)
        try await restored.restoreBackup(preview, replaceConflicts: false)
        let presentation = try await restored.pdfAnnotationPresentation(for: book.generation, embedded: manifest)
        precondition(presentation.marks == [retained] && presentation.waitingFor.isEmpty)
        let rebased = try contents.catalog.restoring(generations: [book.id: 1])
        guard let newRevision = rebased.revisions.first, let newManifest = newRevision.embeddedAnnotations,
              let sameFile = PDFDocument(url: url) else { preconditionFailure("Missing restored manifest") }
        let rebasedBaked = ReaderPDFAnnotations.detachSnapshot(newManifest, from: sameFile, pages: newRevision.pages)
        precondition(rebasedBaked.count == 2 && rebasedBaked[updated.id] == nil)
        precondition(rebased.records.filter { $0.kind == .pdfMark }.allSatisfy { record in
            newManifest.contains { $0.id == record.id }
        })
        print("PDF exports kept the committed annotation while waiting for a newer snapshot record and honored deletion in either order")
    }

    private static func checkNotebookOrganization(in root: URL) async throws {
        let mac = ReaderLibrary(root: root.appending(path: "Notebook Mac"))
        let iPad = ReaderLibrary(root: root.appending(path: "Notebook iPad"))
        let recovered = ReaderLibrary(root: root.appending(path: "Notebook Restore"))
        let legacy = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                    title: "Legacy", source: Data("Existing note".utf8))
        let reading = try await mac.createNotebook("Reading")
        let discussion = try await mac.createNotebook("Discussion")
        let note = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                   title: "Notes", source: Data("正文\n".utf8), notebookID: reading.id)
        let initial = try await mac.personalNoteShelf()
        precondition(initial.notes.first { $0.id == legacy.noteID }?.notebookID == ReaderNotebook.defaultID)
        precondition(initial.notes.first { $0.id == note.noteID }?.notebookID == reading.id)

        func deliver(_ changes: [ReaderPendingChange], to library: ReaderLibrary, cursor: UInt8) async throws {
            let records = changes.map { ReaderRemoteRecord(change: $0, systemFields: Data()) }
            _ = try await library.applyCloudCatalogPage(records, account: "notebooks", checkpoint: Data([cursor]))
        }

        func confirmUploads(_ changes: [ReaderPendingChange]) async throws {
            for change in changes {
                let upload = try await mac.prepareCloudUpload(for: change)
                precondition(upload != nil)
                try await mac.acknowledgeCloudChange(change, systemFields: Data([1]))
            }
        }

        let initialChanges = try await mac.pendingCloudChanges()
        let placement = initialChanges.filter { $0.kind == .notePlacement }
        let bodies = initialChanges.filter { $0.kind == .noteRevision }
        let notebooks = initialChanges.filter { $0.kind == .notebook }
        precondition(placement.count == 1 && bodies.count == 2 && notebooks.count == 2)
        try await deliver(placement, to: iPad, cursor: 1)
        let incompleteBackup = try await iPad.freezeBackup()
        precondition(incompleteBackup.catalog.records.isEmpty)
        try await deliver(bodies, to: iPad, cursor: 2)
        let incomplete = try await iPad.personalNotes()
        precondition(incomplete.allSatisfy { $0.notebookID == ReaderNotebook.defaultID })
        try await deliver(notebooks, to: iPad, cursor: 3)
        let arrived = try await iPad.personalNotes()
        precondition(arrived.first { $0.id == note.noteID }?.notebookID == reading.id)
        try await confirmUploads(initialChanges)

        try await mac.renameNotebook(reading.id, title: "Reference")
        try await iPad.moveNote(legacy.noteID, to: reading.id)
        let rename = try await mac.pendingCloudChanges()
        let moved = try await iPad.pendingCloudChanges()
        precondition(rename.map(\.kind) == [.notebook] && moved.map(\.kind) == [.notePlacement])
        try await deliver(rename, to: iPad, cursor: 4)
        try await iPad.renameNotebook(reading.id, title: "Research")
        try await iPad.renameNotebook(reading.id, title: "Research Notes")
        let staleRename = try await iPad.pendingCloudChanges().filter { $0.kind == .notebook }
        try await mac.deleteNotebook(reading.id, movingNotesTo: discussion.id)
        let deletion = try await mac.pendingCloudChanges()
        precondition(deletion.map(\.kind) == [.notebook])
        try await deliver(deletion, to: iPad, cursor: 5)
        try await deliver(moved, to: mac, cursor: 1)
        try await confirmUploads(deletion)
        let pending = try await mac.hasPendingPersonalNoteChanges()
        precondition(!pending)
        try await deliver(staleRename, to: mac, cursor: 2)

        for library in [mac, iPad] {
            let shelf = try await library.personalNoteShelf()
            precondition(shelf.notebooks.map(\.id) == [ReaderNotebook.defaultID, discussion.id])
            precondition(shelf.notes.count == 2 && shelf.notes.allSatisfy { $0.notebookID == discussion.id })
            precondition(shelf.notes.first { $0.id == note.noteID }?.versions == [note])
        }
        let archive = try await ReaderBackupArchive.create(from: mac.freezeBackup())
        let preview = try await recovered.previewRestore(ReaderBackupArchive.read(archive.url))
        try await recovered.restoreBackup(preview, replaceConflicts: false)
        let fromBackup = try await recovered.personalNoteShelf()
        precondition(fromBackup.notebooks.map(\.id) == [ReaderNotebook.defaultID, discussion.id])
        precondition(fromBackup.notes.count == 2 && fromBackup.notes.allSatisfy { $0.notebookID == discussion.id })
        try await recovered.moveNote(note.noteID, to: ReaderNotebook.defaultID)
        let movedToDefault = try await recovered.personalNotes()
        precondition(movedToDefault.first { $0.id == note.noteID }?.notebookID == ReaderNotebook.defaultID)
        print("Notebook organization survives out-of-order catalog replay and backup restoration")
    }

    private static func checkNoteTags(in root: URL) async throws {
        let macRoot = root.appending(path: "Tags Mac")
        let mac = ReaderLibrary(root: macRoot)
        let pad = ReaderLibrary(root: root.appending(path: "Tags iPad"))
        let notebook = try await mac.createNotebook("Reading Group")
        let initial = try await mac.createNoteTag("读书会")
        let second = try await mac.createNoteTag("摘录")
        let third = try await mac.createNoteTag("讨论")
        let note = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Zulu",
                                                   source: Data("第一段的读书会记录。\n".utf8),
                                                   notebookID: notebook.id, tagID: initial.id)
        let other = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Alpha",
                                                    source: Data("另一份读书会记录。".utf8))
        _ = try await mac.createNoteTag("书目", attachingTo: other.noteID)
        try await mac.setNotePinned(note.noteID, pinned: true)

        func deliver(_ changes: [ReaderPendingChange], to target: ReaderLibrary, cursor: UInt8) async throws {
            let records = changes.map { ReaderRemoteRecord(change: $0, systemFields: Data([cursor])) }
            _ = try await target.applyCloudCatalogPage(records, account: "note-tags", checkpoint: Data([cursor]))
        }
        func confirmUploads(_ changes: [ReaderPendingChange], on source: ReaderLibrary) async throws {
            for change in changes {
                let upload = try await source.prepareCloudUpload(for: change)
                precondition(upload != nil)
                try await source.acknowledgeCloudChange(change, systemFields: Data([1]))
            }
        }

        let sent = try await mac.pendingCloudChanges()
        let early = sent.filter { $0.kind == .noteTagLink || $0.kind == .notePin }
        precondition(early.count == 3)
        try await deliver(early, to: pad, cursor: 1)
        let partial = try await pad.freezeBackup()
        precondition(partial.catalog.records.isEmpty)
        try await deliver(sent.filter { $0.kind != .noteTagLink && $0.kind != .notePin }, to: pad, cursor: 2)
        try await confirmUploads(sent, on: mac)
        let arrived = try await pad.personalNoteShelf()
        let filtered = arrived.notes.filter {
            $0.notebookID == notebook.id && $0.tagIDs.contains(initial.id)
        }
        let matches = try await pad.searchPersonalNotes("读书", visibleRevisions: Set(filtered.flatMap { $0.versions.map(\.id) }))
        precondition(matches.map(\.noteID) == [note.noteID])
        precondition(filtered.first?.tagIDs == [initial.id] && filtered.first?.isPinned == true)
        precondition(ReaderNoteSort.title.ordered(arrived.notes).map(\.id) == [other.noteID, note.noteID])

        try await mac.setNoteTag(initial.id, on: note.noteID, attached: false)
        try await mac.setNoteTag(third.id, on: note.noteID, attached: true)
        try await pad.setNoteTag(second.id, on: note.noteID, attached: true)
        try await pad.setNotePinned(note.noteID, pinned: false)
        let macChanges = try await mac.pendingCloudChanges()
        let padChanges = try await pad.pendingCloudChanges()
        precondition(macChanges.count == 2 && padChanges.count == 2)
        try await deliver(macChanges, to: pad, cursor: 3)
        try await deliver(padChanges, to: mac, cursor: 1)
        try await confirmUploads(macChanges, on: mac)
        try await confirmUploads(padChanges, on: pad)
        for library in [mac, pad] {
            let organized = try await library.personalNotes().first { $0.id == note.noteID }
            precondition(organized?.tagIDs == [second.id, third.id] && organized?.isPinned == false)
            precondition(organized?.versions == [note])
        }

        try await pad.renameNoteTag(second.id, title: "摘录一")
        try await pad.renameNoteTag(second.id, title: "摘录二")
        let staleRename = try await pad.pendingCloudChanges()
        try await mac.deleteNoteTag(second.id)
        let deletion = try await mac.pendingCloudChanges()
        precondition(deletion.map(\.kind) == [.noteTag] && staleRename.map(\.kind) == [.noteTag])
        try await confirmUploads(deletion, on: mac)
        try await deliver(staleRename, to: mac, cursor: 2)
        try await deliver(deletion, to: pad, cursor: 4)
        try await deliver(early, to: pad, cursor: 5)
        let archive = try await ReaderBackupArchive.create(from: mac.freezeBackup())
        let restored = ReaderLibrary(root: root.appending(path: "Tags Restored"))
        let preview = try await restored.previewRestore(ReaderBackupArchive.read(archive.url))
        try await restored.restoreBackup(preview, replaceConflicts: false)
        for library in [ReaderLibrary(root: macRoot), pad, restored] {
            let shelf = try await library.personalNoteShelf()
            let surviving = shelf.notes.first { $0.id == note.noteID }
            precondition(shelf.tags.allSatisfy { $0.id != second.id })
            precondition(surviving?.tagIDs == [third.id] && surviving?.isPinned == false && surviving?.versions == [note])
        }
        print("Note tags, short search, pinning, independent offline edits and backup restoration passed")
    }

    private static func checkPersonalNoteSearch(in root: URL) async throws {
        let location = root.appending(path: "Note Search")
        let library = ReaderLibrary(root: location)
        let bytes = Data("上文 👩‍💻 e\u{301}\r\n\r\nThe **café** opens soon.\r\n\r\n下文 中文短语。\r\n\r\nThe café opens later.".utf8)
        let note = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                       title: "Search Fixture", source: bytes)
        let hidden = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                         title: "Private café opens", source: Data("中文短语".utf8),
                                                         privateNote: true)
        let title = try await library.searchPersonalNotes("SEARCH fixture", visibleRevisions: [note.id])
        precondition(title.count == 1 && title[0].id.target == .title && title[0].sourceBytes(in: note) == nil)
        let hiddenTitle = try await library.searchPersonalNotes("private", visibleRevisions: [hidden.id])
        precondition(hiddenTitle.map(\.noteID) == [hidden.noteID])
        let publicPhrase = try await library.searchPersonalNotes("cafe opens", visibleRevisions: [note.id])
        precondition(publicPhrase.count == 2 && publicPhrase.allSatisfy { $0.noteID == note.noteID })
        let projection = ReaderMarkdownDocument(note.markdown)
        let targets = publicPhrase.compactMap { hit -> String? in
            guard let bytes = hit.sourceBytes(in: note),
                  let span = ReaderCitedNote(revision: note, sourceBytes: bytes).sourceRange,
                  let visible = projection.visibleRange(overlapping: span) else { return nil }
            return (projection.text as NSString).substring(with: visible).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        precondition(Set(targets) == ["The café opens soon.", "The café opens later."])
        let short = try await library.searchPersonalNotes("中文", visibleRevisions: [note.id])
        precondition(short.count == 1 && short[0].id.target == .block(note.blocks[2].id))
        let literal = try await library.searchPersonalNotes("\" opens", visibleRevisions: [note.id])
        precondition(literal.isEmpty)
        let replacement = try await library.savePersonalNote(noteID: note.noteID, revisionID: UUID(), baseID: note.id,
                                                              title: "Updated", source: Data("全新的关键词。".utf8))
        let retired = try await library.searchPersonalNotes("cafe opens", visibleRevisions: [note.id, replacement.id])
        precondition(retired.isEmpty && publicPhrase.allSatisfy { $0.sourceBytes(in: replacement) == nil })
        let fresh = try await ReaderLibrary(root: location).searchPersonalNotes("关键词", visibleRevisions: [replacement.id])
        precondition(fresh.count == 1 && fresh[0].id.target == .block(replacement.blocks[0].id))

        let snapshot = try await ReaderBackupArchive.create(from: library.freezeBackup())
        let restored = ReaderLibrary(root: root.appending(path: "Note Search Restore"))
        let preview = try await restored.previewRestore(ReaderBackupArchive.read(snapshot.url))
        try await restored.restoreBackup(preview, replaceConflicts: false)
        let rebuilt = try await restored.searchPersonalNotes("关键词", visibleRevisions: [replacement.id])
        precondition(rebuilt == fresh)
        print("Note FTS and short matches preserve revision-bound paragraph targets through edits and backup")
    }

    private static func checkNoteAttachments(in root: URL) async throws {
        let mac = ReaderLibrary(root: root.appending(path: "Attachment Mac"))
        let pad = ReaderLibrary(root: root.appending(path: "Attachment iPad"))
        let restored = ReaderLibrary(root: root.appending(path: "Attachment Restore"))
        let firstFolder = root.appending(path: "Attachment Source A")
        let secondFolder = root.appending(path: "Attachment Source B")
        let filename = "图 (访谈).png"
        var urls: [URL] = []
        for (folder, grayscale) in [(firstFolder, 0.1), (secondFolder, 0.8)] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: filename)
            let canvas = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            canvas.setFillColor(red: grayscale, green: grayscale, blue: grayscale, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            let png = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(png, canvas.makeImage()!, nil)
            precondition(CGImageDestinationFinalize(png))
            urls.append(url)
        }
        let base = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                   title: "Collected Images", source: Data("开始 👩‍💻\r\n".utf8))
        let one = try await mac.appendNoteAttachment(ReaderImportSource(urls[0]), to: base)
        let two = try await mac.appendNoteAttachment(ReaderImportSource(urls[1]), to: one)
        let references = ReaderNoteAttachmentReference.read(two.markdown)
        precondition(references.count == 2 && references[0].id != references[1].id)
        precondition(references.allSatisfy { $0.filename == filename && $0.isImage })
        let projection = ReaderMarkdownDocument(two.markdown, inlineNoteImages: true)
        precondition(projection.blocks.flatMap(\.runs).filter { $0.noteImage != nil }.count == 2)
        let stored = try await mac.noteAttachments(base.noteID)
        let first = stored.first { $0.id == references[0].id }!
        let second = stored.first { $0.id == references[1].id }!
        precondition(first.file != second.file && first.isImage && second.isImage)
        try await mac.renameNoteAttachment(first.id, to: "采访记录.png")
        let search = try await mac.searchPersonalNotes("采访记录", visibleRevisions: [two.id])
        precondition(search.count == 1 && search[0].sourceBytes(in: two) != nil)
        let unchanged = try await mac.personalNotes().first?.current.source
        precondition(unchanged == two.source)

        let changes = try await mac.pendingCloudChanges()
        let catalog = try await mac.pendingCloudChanges(batch: .catalog)
        let files = try await mac.pendingCloudChanges(batch: .revisions)
        precondition(catalog.count == 3 && catalog.allSatisfy { $0.kind == .noteRevision })
        precondition(files.count == 2 && files.allSatisfy { $0.kind == .noteAttachment })
        func deliver(_ records: [ReaderPendingChange], cursor: UInt8) async throws {
            _ = try await pad.applyCloudCatalogPage(records.map { .init(change: $0, systemFields: Data()) },
                                                    account: "note-attachment", checkpoint: Data([cursor]))
        }
        try await deliver(Array(catalog.reversed()), cursor: 1)
        do {
            _ = try await pad.freezeBackup()
            preconditionFailure("A backup accepted attachment links without manifests")
        } catch ReaderBackupError.unavailableFiles(let names) { precondition(names == [filename]) }
        try await deliver(files, cursor: 2)
        do {
            _ = try await pad.prepareNoteExport(two)
            preconditionFailure("An export reported completion without files")
        } catch ReaderNoteAttachmentError.missing(let names) {
            precondition(Set(names) == [filename, "采访记录.png"])
        }
        do {
            _ = try await pad.installNoteAttachment(urls[1], for: first)
            preconditionFailure("A different file with the same name passed verification")
        } catch ReaderNoteAttachmentError.integrity {}
        let sourceURLs = urls
        let exported = try await pad.prepareNoteExport(two) { attachment in
            _ = try await pad.installNoteAttachment(sourceURLs[attachment.id == first.id ? 0 : 1], for: attachment)
        }
        let exportedDirectory = exported.directory!
        precondition((try? Data(contentsOf: exportedDirectory.appending(path: "Note.md"))) == two.source)
        for (reference, original) in zip(references, urls) {
            let path = exportedDirectory.appending(path: "attachments").appending(path: reference.id.uuidString)
                .appending(path: reference.filename)
            precondition((try? Data(contentsOf: path)) == (try? Data(contentsOf: original)))
        }
        let archives = try await ReaderBackupArchive.create(from: pad.freezeBackup())
        let preview = try await restored.previewRestore(ReaderBackupArchive.read(archives.url))
        try await restored.restoreBackup(preview, replaceConflicts: false)
        let recovered = try await restored.prepareNoteExport(two)
        precondition(recovered.source == two.source && recovered.directory != nil && changes.count == 5)
        print("Note attachment paths kept two same-name images distinct through rename, sync, export and backup")
    }

    private static func checkPersonalNoteLifecycle(in root: URL) async throws {
        let macRoot = root.appending(path: "Note Lifecycle Mac")
        let mac = ReaderLibrary(root: macRoot)
        let iPad = ReaderLibrary(root: root.appending(path: "Note Lifecycle iPad"))
        let late = ReaderLibrary(root: root.appending(path: "Note Lifecycle Late"))
        let noteID = UUID()
        let notebook = try await mac.createNotebook("Source Notebook")
        let recipient = try await mac.createNotebook("Other Notebook")
        let rootRevision = try await mac.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: nil,
                                                           title: "Report", source: Data("Summary\r\n".utf8), notebookID: notebook.id)
        let fixture = root.appending(path: "Recovery File.txt")
        let bytes = Data("Source attachment".utf8)
        try bytes.write(to: fixture)
        let base = try await mac.appendNoteAttachment(ReaderImportSource(fixture), to: rootRevision)
        let attachments = try await mac.noteAttachments(noteID)
        let attachment = attachments.first!
        let aiSource = ReaderAIConversationSource.note(noteID)
        let anchor = ReaderAINoteAnchor(noteID: noteID, revisionID: base.id, revisionDigest: base.sourceDigest,
                                        blockID: base.blocks[0].id, blockBytes: 0..<7)
        let citation = ReaderAICitationTarget(label: "Summary", anchor: .note(anchor), text: "Summary")
        let opening = try await mac.citedNote(for: citation)
        precondition(opening.revision.id == base.id)
        let turn = ReaderAIRecordedTurn(id: UUID(), source: aiSource, generation: 0, parentID: nil, createdAt: .now,
                                        question: "What is this?", answer: "A reference.")
        _ = try await mac.saveAIConversationTurn(turn)
        let oldArchive = try await ReaderBackupArchive.create(from: mac.freezeBackup())
        let indexed = try await mac.searchPersonalNotes("Summary", visibleRevisions: [base.id])
        precondition(indexed.count == 1)

        func deliver(_ changes: [ReaderPendingChange], to library: ReaderLibrary, cursor: UInt8) async throws {
            _ = try await library.applyCloudCatalogPage(changes.map { .init(change: $0, systemFields: Data([cursor])) },
                                                        account: "note-lifecycle", checkpoint: Data([cursor]))
        }

        let initial = try await mac.pendingCloudChanges()
        let baseUpload = initial.first { $0.kind == .noteRevision && $0.id == base.id.uuidString }!
        let submitted = try await mac.prepareCloudUpload(for: baseUpload)
        precondition(submitted != nil)
        try await deliver(initial, to: iPad, cursor: 1)
        _ = try await iPad.installNoteAttachment(fixture, for: attachment)
        try await mac.trashPersonalNote(noteID)
        let trash = try await mac.pendingCloudChanges().filter { $0.kind == .noteLifecycle }
        try await deliver(trash, to: iPad, cursor: 2)
        let shelved = try await iPad.personalNoteShelf()
        let hiddenSearch = try await iPad.searchPersonalNotes("Summary", visibleRevisions: [base.id])
        precondition(shelved.notes.isEmpty && shelved.trashed.first?.notebookID == notebook.id && hiddenSearch.isEmpty)
        do {
            _ = try await iPad.aiConversation(aiSource)
            preconditionFailure("A deleted note still accepted AI requests")
        } catch ReaderAIConversationError.sourceUnavailable {}
        try await mac.deleteNotebook(notebook.id, movingNotesTo: recipient.id)
        try await mac.restoreTrashedPersonalNote(noteID)
        let restoredChanges = try await mac.pendingCloudChanges().filter {
            $0.kind == .noteLifecycle || $0.kind == .notebook || $0.kind == .notePlacement
        }
        try await deliver(restoredChanges, to: iPad, cursor: 3)
        try await deliver(trash, to: iPad, cursor: 4)
        let returned = try await iPad.personalNoteShelf()
        let resumed = try await iPad.aiConversation(aiSource)
        precondition(returned.notes.first?.notebookID == ReaderNotebook.defaultID && returned.trashed.isEmpty)
        precondition(resumed.turns == [turn])

        let draft = try await iPad.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: base.id,
                                                     title: "Offline changes", source: base.source + Data("\r\nNew details.".utf8))
        let edits = try await iPad.pendingCloudChanges().filter { $0.kind == .noteRevision && $0.id == draft.id.uuidString }
        try await mac.trashPersonalNote(noteID)
        try await mac.retirePersonalNote(noteID)
        let retirementChanges = try await mac.pendingCloudChanges()
        let retired = retirementChanges.filter { $0.kind == .noteLifecycle }
        let markers = retirementChanges.filter { $0.kind == .noteRevisionRetirement }
        let retiredIDs = Set([base.id.uuidString, rootRevision.id.uuidString])
        precondition(Set(markers.map(\.id)) == retiredIDs)
        precondition(retirementChanges.allSatisfy { $0.kind != .noteRevision })
        try await mac.acknowledgeCloudChange(baseUpload, systemFields: Data([8]))
        let recordStore = try ReaderDatabase(url: macRoot.appending(path: "Library.sqlite"))
        let stored = try recordStore.read(.noteRevision, id: base.id.uuidString, as: ReaderNoteRevision.self)
        precondition(stored == nil)
        var reader: OpaquePointer?
        precondition(sqlite3_open_v2(macRoot.appending(path: "Library.sqlite").path, &reader, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(reader) }
        var statement: OpaquePointer?
        precondition(sqlite3_prepare_v2(reader, """
            SELECT (SELECT count(*) FROM reader_search_passages WHERE corpus = '1:personal-notes')
                + (SELECT count(*) FROM reader_search_substrings WHERE reader_search_substrings MATCH 'summary')
                + (SELECT count(*) FROM reader_cloud_values WHERE kind = 'noteRevision' AND payload IS NOT NULL)
            """, -1, &statement, nil) == SQLITE_OK)
        precondition(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int64(statement, 0) == 0)
        sqlite3_finalize(statement)
        let compacted = try await mac.freezeBackup()
        precondition(compacted.catalog.attachments.isEmpty)
        precondition(compacted.catalog.records.allSatisfy { $0.kind != .noteRevision })

        for marker in markers {
            let upload = try await mac.prepareCloudUpload(for: marker)
            precondition(upload != nil)
            try await mac.acknowledgeCloudChange(marker, systemFields: Data([9]))
        }
        let blocked = try await mac.pendingCloudChanges()
        precondition(blocked.allSatisfy { $0.kind != .noteRevision })
        let closure = retired.first!
        let closureUpload = try await mac.prepareCloudUpload(for: closure)
        precondition(closureUpload != nil)
        try await mac.acknowledgeCloudChange(closure, systemFields: Data([10]))
        let bodyRemovals = try await mac.pendingCloudChanges().filter { $0.kind == .noteRevision && $0.payload == nil }
        precondition(Set(bodyRemovals.map(\.id)) == retiredIDs)
        try await deliver(retired, to: iPad, cursor: 5)
        try await deliver(restoredChanges, to: iPad, cursor: 6)
        let recovery = try await iPad.personalNoteShelf()
        precondition(recovery.notes.isEmpty && recovery.trashed.isEmpty && recovery.recoveries.first?.versions == [draft])
        do {
            _ = try await iPad.prepareCitedNote(for: citation) {
                preconditionFailure("A permanently deleted note requested a catalog refresh")
            }
            preconditionFailure("A citation reopened a permanently deleted note")
        } catch ReaderAINoteCitationError.noteDeleted {}
        let staleArchive = try await iPad.previewRestore(ReaderBackupArchive.read(oldArchive.url))
        try await iPad.restoreBackup(staleArchive, replaceConflicts: true)
        let stillRetired = try await iPad.personalNoteShelf()
        precondition(stillRetired.notes.isEmpty && stillRetired.recoveries.first?.versions == [draft])

        try await deliver(retired, to: late, cursor: 1)
        try await deliver(edits, to: late, cursor: 2)
        let waiting = try await late.personalNoteShelf()
        precondition(waiting.notes.isEmpty && waiting.recoveries.isEmpty)
        try await deliver(markers, to: late, cursor: 3)
        let recoveredLate = try await late.personalNoteShelf()
        precondition(recoveredLate.recoveries.first?.versions == [draft])
        try await deliver(initial, to: late, cursor: 4)
        try await deliver(bodyRemovals, to: late, cursor: 5)
        let lateSnapshot = try await late.freezeBackup()
        precondition(lateSnapshot.catalog.records.filter { $0.kind == .noteRevision }.map(\.id) == [draft.id.uuidString])

        let activePeer = ReaderLibrary(root: root.appending(path: "Note Lifecycle Out of Order"))
        try await deliver(initial, to: activePeer, cursor: 1)
        try await deliver(markers + bodyRemovals, to: activePeer, cursor: 2)
        let stillActive = try await activePeer.personalNotes()
        precondition(stillActive.first?.current == base)
        try await deliver(retired, to: activePeer, cursor: 3)
        let closedPeer = try await activePeer.personalNoteShelf()
        precondition(closedPeer.notes.isEmpty && closedPeer.recoveries.isEmpty)
        let buffered = try await mac.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: base.id,
                                                        title: "Open editor draft", source: base.source + Data("\nEditor text".utf8),
                                                        editingBase: base)
        let localRecovery = try await mac.personalNoteShelf()
        precondition(localRecovery.recoveries.first?.versions == [buffered])
        try await deliver(edits, to: mac, cursor: 1)
        let newID = try await iPad.restorePersonalNoteDraft(draft.id, from: noteID)
        let retried = try await iPad.restorePersonalNoteDraft(draft.id, from: noteID)
        let alsoOnMac = try await mac.restorePersonalNoteDraft(draft.id, from: noteID)
        let copied = try await iPad.personalNoteShelf()
        precondition(newID != noteID && retried == newID && alsoOnMac == newID)
        precondition(copied.notes.map(\.id) == [newID] && copied.recoveries.isEmpty)
        let newRevision = copied.notes.first!.current
        precondition(newRevision.source == draft.source && newRevision.blocks == draft.blocks)
        let export = try await iPad.prepareNoteExport(newRevision)
        let exportedFile = export.directory!.appending(path: "attachments").appending(path: attachment.id.uuidString)
            .appending(path: attachment.filename)
        precondition((try? Data(contentsOf: exportedFile)) == bytes)
        let retained = try await iPad.freezeBackup()
        precondition(retained.catalog.records.allSatisfy { $0.kind != .aiTurn })
        precondition(retained.catalog.attachments == [attachment])
        print("Retired note bodies waited for cloud receipts and preserved recovery after ancestry-only replay")
        print("Note lifecycle preserved offline drafts and shared attachments after permanent deletion")
    }

    private static func checkNoteAttachmentCacheReclamation(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Retired Attachment Cache"))
        let owner = UUID()
        let fixture = root.appending(path: "Cached Source.txt")
        let bytes = Data("Retain this attachment in recovered and trashed notes.".utf8)
        try bytes.write(to: fixture)
        let initial = try await library.savePersonalNote(noteID: owner, revisionID: UUID(), baseID: nil,
                                                           title: "Source", source: Data())
        let first = try await library.appendNoteAttachment(ReaderImportSource(fixture), to: initial)
        let second = try await library.appendNoteAttachment(ReaderImportSource(fixture), to: first)
        let references = ReaderNoteAttachmentReference.read(second.markdown)
        let attachments = try await library.noteAttachments(owner)
        let shared = attachments.first { $0.id == references[0].id }!
        let orphan = attachments.first { $0.id == references[1].id }!
        let oldURL = try await library.file(for: orphan)
        let snapshot = try await library.prepareNoteAttachmentPreview(orphan)
        let orphanCache = try await library.noteAttachmentDownloadCache(for: orphan)
        let sharedCache = try await library.noteAttachmentDownloadCache(for: shared)
        func stageDownload(in cache: ReaderCloudDownloadCache) throws {
            let file = try cache.openPayload()
            defer { try? file.close() }
            try file.write(contentsOf: bytes.prefix(12))
        }
        try stageDownload(in: orphanCache)
        try stageDownload(in: sharedCache)
        let trashID = UUID()
        _ = try await library.savePersonalNote(noteID: trashID, revisionID: UUID(), baseID: nil,
                                               title: "Protected attachment", source: Data(shared.markdown.utf8))
        try await library.trashPersonalNote(trashID)
        try await library.trashPersonalNote(owner)
        try await library.retirePersonalNote(owner)

        let awaitingReceipts = try await library.reclaimableNoteAttachmentCaches(after: nil, limit: 10)
        precondition(awaitingReceipts.isEmpty)
        let pending = try await library.pendingCloudChanges()
        let closure = pending.first { $0.kind == .noteLifecycle && $0.id == owner.uuidString }!
        func confirm(_ change: ReaderPendingChange) async throws {
            let upload = try await library.prepareCloudUpload(for: change)
            precondition(upload != nil)
            try await library.acknowledgeCloudChange(change, systemFields: Data([1]))
        }
        try await confirm(closure)
        let awaitingAttachment = try await library.reclaimableNoteAttachmentCaches(after: nil, limit: 10)
        precondition(awaitingAttachment.isEmpty)
        for change in pending where change.kind == .noteAttachment { try await confirm(change) }
        let candidates = try await library.reclaimableNoteAttachmentCaches(after: nil, limit: 10)
        precondition(candidates.map(\.id) == [orphan.id])
        let skippedByCursor = try await library.reclaimableNoteAttachmentCaches(after: orphan.id, limit: 10)
        precondition(skippedByCursor.isEmpty)

        let newReference = UUID()
        _ = try await library.savePersonalNote(noteID: newReference, revisionID: UUID(), baseID: nil,
                                               title: "Concurrent reference", source: Data(orphan.markdown.utf8))
        let removedDuringEdit = try await library.reclaimNoteAttachmentCaches(candidates)
        precondition(!removedDuringEdit && FileManager.default.fileExists(atPath: oldURL.path)
                     && FileManager.default.fileExists(atPath: orphanCache.payload.path))
        try await library.trashPersonalNote(newReference)
        let removedFromTrash = try await library.reclaimNoteAttachmentCaches(candidates)
        precondition(!removedFromTrash)
        try await library.retirePersonalNote(newReference)
        precondition(orphanCache.claim())
        let removedWhileDownloading = try await library.reclaimNoteAttachmentCaches(candidates)
        orphanCache.release()
        precondition(!removedWhileDownloading && FileManager.default.fileExists(atPath: orphanCache.payload.path))
        let removed = try await library.reclaimNoteAttachmentCaches(candidates)
        precondition(removed && !FileManager.default.fileExists(atPath: oldURL.path)
                     && !FileManager.default.fileExists(atPath: orphanCache.directory.path))
        precondition(FileManager.default.fileExists(atPath: sharedCache.payload.path))
        try stageDownload(in: orphanCache)
        let interrupted = try await library.reclaimableNoteAttachmentCaches(after: nil, limit: 10)
        precondition(interrupted.map(\.id) == [orphan.id])
        let removedPartialOnly = try await library.reclaimNoteAttachmentCaches(interrupted)
        precondition(removedPartialOnly && !FileManager.default.fileExists(atPath: orphanCache.directory.path))
        precondition((try? Data(contentsOf: snapshot.url)) == bytes)
        let sharedURL = try await library.file(for: shared)
        precondition(FileManager.default.fileExists(atPath: sharedURL.path))
        let repeated = try await library.reclaimNoteAttachmentCaches(candidates)
        precondition(!repeated)
        try FileManager.default.createDirectory(at: oldURL, withIntermediateDirectories: false)
        let sentinel = oldURL.appending(path: "Local data.txt")
        try bytes.write(to: sentinel)
        let directoryRemoval = try await library.reclaimNoteAttachmentCaches(candidates)
        precondition(!directoryRemoval && FileManager.default.fileExists(atPath: sentinel.path))
        try FileManager.default.removeItem(at: oldURL)

        let draft = try await library.savePersonalNote(noteID: owner, revisionID: UUID(), baseID: second.id,
                                                        title: "Late draft", source: second.source + Data("\nLate changes.".utf8),
                                                        editingBase: second)
        let recovery = try await library.personalNoteShelf()
        precondition(recovery.recoveries.first?.versions == [draft])
        _ = try await library.installNoteAttachment(fixture, for: orphan)
        let retainedForDraft = try await library.reclaimableNoteAttachmentCaches(after: nil, limit: 10)
        precondition(retainedForDraft.isEmpty)
        let recoveredID = try await library.restorePersonalNoteDraft(draft.id, from: owner)
        let notes = try await library.personalNotes()
        let recovered = notes.first { $0.id == recoveredID }!.current
        let exported = try await library.prepareNoteExport(recovered)
        precondition(exported.source == draft.source && exported.directory != nil)
        print("Attachment cache reclamation preserved trashed references, open previews and late drafts")
    }

    private static func checkPersonalNotes(in root: URL) async throws {
        try await checkNotebookOrganization(in: root)
        try await checkNoteTags(in: root)
        try await checkPersonalNoteSearch(in: root)
        try await checkNoteAttachments(in: root)
        try await checkPersonalNoteLifecycle(in: root)
        try await checkNoteAttachmentCacheReclamation(in: root)
        #if READER_LIBRARY_TESTS
        try await ReaderCloudAssetJournalTests.main()
        #endif
        let macRoot = root.appending(path: "Mac Notes")
        let mac = ReaderLibrary(root: macRoot)
        let pad = ReaderLibrary(root: root.appending(path: "iPad Notes"))
        let noteID = UUID()
        let original = Data("第一段 e\u{301} 👩‍💻\r\n\r\n$$\r\n\\frac{1}{x_2}\r\n$$\r\n".utf8)
        let base = try await mac.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: nil,
                                                  title: "Markdown", source: original)
        let pending = try await mac.hasPendingPersonalNoteChanges()
        precondition(pending)
        let reopened = try await ReaderLibrary(root: macRoot).personalNotes()
        precondition(reopened.first?.current.source == original)

        func remote(_ revision: ReaderNoteRevision, version: String) throws -> ReaderRemoteRecord {
            ReaderRemoteRecord(change: .init(kind: .noteRevision, id: revision.id.uuidString, version: version,
                                            payload: try JSONEncoder().encode(revision)), systemFields: Data())
        }
        func deliver(_ records: [ReaderRemoteRecord], to library: ReaderLibrary, cursor: UInt8) async throws {
            _ = try await library.applyCloudCatalogPage(records, account: "notes", checkpoint: Data([cursor]))
        }

        let first = try remote(base, version: "notes-1")
        try await deliver([first], to: pad, cursor: 1)
        let macText = original + Data("\r\nMac 的修改\n".utf8)
        let padText = original + Data("\r\niPad 的修改\n".utf8)
        let macEdit = try await mac.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: base.id,
                                                     title: "Markdown", source: macText)
        let padEdit = try await pad.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: base.id,
                                                     title: "Markdown", source: padText)
        precondition(macEdit.blocks.first?.id == base.blocks.first?.id)
        let macRemote = try remote(macEdit, version: "notes-mac")
        let padRemote = try remote(padEdit, version: "notes-ipad")
        try await deliver([padRemote, padRemote, first], to: mac, cursor: 2)
        try await deliver([macRemote, first], to: pad, cursor: 2)
        let macVersions = try await mac.personalNotes().first?.versions ?? []
        let padVersions = try await pad.personalNotes().first?.versions ?? []
        precondition(macVersions.map(\.id) == padVersions.map(\.id))
        precondition(Set(macVersions.map(\.source)) == [macText, padText])

        let resolved = try await mac.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: padEdit.id,
                                                      title: "Markdown", source: padText,
                                                      resolving: Set(macVersions.map(\.id)))
        let resolvedRemote = try remote(resolved, version: "notes-resolved")
        let third = ReaderLibrary(root: root.appending(path: "Out-of-Order Notes"))
        try await deliver([resolvedRemote], to: third, cursor: 1)
        try await deliver([first, macRemote, padRemote, resolvedRemote], to: third, cursor: 2)
        try await deliver([resolvedRemote, macRemote], to: pad, cursor: 3)
        let received = try await pad.personalNotes()
        let reordered = try await third.personalNotes()
        precondition(received.first?.versions == [resolved] && reordered.first?.versions == [resolved])
        let backup = try await mac.freezeBackup()
        precondition(backup.catalog.records.filter { $0.kind == .noteRevision }.count == 4)

        var corrupted = try JSONSerialization.jsonObject(with: resolvedRemote.change.payload!) as! [String: Any]
        corrupted["source"] = Data("changed".utf8).base64EncodedString()
        let invalid = ReaderPendingChange(kind: .noteRevision, id: resolved.id.uuidString, version: "corrupt",
                                          payload: try JSONSerialization.data(withJSONObject: corrupted))
        do {
            try await deliver([.init(change: invalid, systemFields: Data())], to: pad, cursor: 4)
            preconditionFailure("Corrupt Markdown was accepted")
        } catch ReaderFailure.invalidCloudData {}
        let afterRejection = try await pad.personalNotes()
        precondition(afterRejection.first?.current.source == padText)
        let referenceURL = root.appending(path: "Cited Note Page.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 350, height: 250)
        let pdf = CGContext(referenceURL as CFURL, mediaBox: &bounds, nil)!
        pdf.beginPDFPage(nil)
        pdf.textPosition = CGPoint(x: 40, y: 195)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Café carries the record.")), pdf)
        pdf.endPDFPage()
        pdf.closePDF()
        let citedBook = try await mac.importBook(from: referenceURL)
        let citedPDF = PDFDocument(url: try await mac.file(for: citedBook))!
        let pageIDs = ReaderPDFAnchor.originalPages(count: citedPDF.pageCount)
        let passage = ReaderAIPDFCitation.currentPage(in: citedPDF, index: 0, fingerprint: citedBook.id, pageIDs: pageIDs)!.passage
        let citation = passage.citation!
        let (fixture, _, _) = makeAINoteProvenanceFixture()
        let source = ReaderAIConversationSource.book(citedBook.generation, revision: nil)
        let review = ReaderAICitationReview(document: fixture.answer.document, passage: passage)
        let draft = ReaderAINoteDraft(answer: fixture.answer, source: source, review: review)
        let history = try await mac.aiConversation(source)
        let turn = ReaderAIRecordedTurn(id: UUID(), source: source, generation: history.generation, parentID: nil,
                                        createdAt: .now, question: draft.answer.question, answer: draft.answer.markdown, citations: review)
        _ = try await mac.saveAIConversationTurn(turn)
        let generatedID = UUID()
        let originalAnswer = draft.answer.source
        let generatedBlock = draft.block(operation: generatedID, noteBytes: 0..<originalAnswer.count)
        let generated = try await mac.savePersonalNote(noteID: generatedID, revisionID: UUID(), baseID: nil,
                                                       title: "AI note fixture", source: originalAnswer, aiAnswer: generatedBlock)
        let operation = UUID()
        let appended = try await mac.appendAIAnswer(draft, to: generatedID, baseID: generated.id, operation: operation)
        let retry = try await mac.appendAIAnswer(draft, to: generatedID, baseID: generated.id, operation: operation)
        precondition(appended.appended && !retry.appended && appended.revision == retry.revision)
        let aiBlocks = appended.revision.aiAnswerBlocks!
        precondition(aiBlocks.count == 2 && aiBlocks[0] == generatedBlock && aiBlocks[1].operation == operation)
        precondition(aiBlocks[1].references.allSatisfy { $0.target == citation } &&
                     Set(aiBlocks[0].references.map(\.id)).isDisjoint(with: aiBlocks[1].references.map(\.id)))
        let cleared = try await mac.closeAIConversation(source, generation: history.generation)
        precondition(cleared.turns.isEmpty)
        let aiBackup = try await mac.freezeBackup()
        let saved = aiBackup.catalog.records.first { $0.kind == .noteRevision && $0.id == appended.revision.id.uuidString }!
        let backedUp = try JSONDecoder().decode(ReaderNoteRevision.self, from: saved.payload)
        precondition(backedUp.aiAnswerBlocks == aiBlocks)
        try await deliver([try remote(appended.revision, version: "ai-note"), try remote(generated, version: "ai-note-base")],
                          to: pad, cursor: 5)
        let receivedAI = try await pad.personalNotes().first { $0.id == generatedID }?.current
        precondition(receivedAI?.aiAnswerBlocks == aiBlocks && receivedAI?.source == appended.revision.source)
        let peerBook = try await pad.importBook(from: referenceURL)
        let peerPDF = PDFDocument(url: try await pad.file(for: peerBook))!
        let target = receivedAI?.aiAnswerBlocks?.last?.references.first?.target
        let originalSelection = target.flatMap { ReaderAIPDFCitation.resolve($0, in: peerPDF, fingerprint: peerBook.id, pageIDs: pageIDs) }
        precondition(originalSelection.map(ReaderPDFTranslation.text(for:)) == passage.text)
        let shifted = try await pad.savePersonalNote(noteID: generatedID, revisionID: UUID(), baseID: appended.revision.id,
                                                      title: "Edited", source: Data("New paragraph\n\n".utf8) + appended.revision.source)
        precondition(shifted.aiAnswerBlocks?.map(\.operation) == aiBlocks.map(\.operation) &&
                     shifted.aiAnswerBlocks?[0].noteBytes.lowerBound == "New paragraph\n\n".utf8.count)
        try await checkConcurrentNoteAppends(in: root)
        try await checkHistoricalPDFCitation(in: root)
        try await checkHistoricalNoteCitation(in: root)
        try await checkBookExcerpts(in: root)
        try await checkScannedBookExcerpts(in: root)
        try await checkAppendToPickedNote(in: root)
        print("Personal notes preserved exact Markdown, offline edits, revision replay, and backup records")
    }

    private static func checkAppendToPickedNote(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Additional Answer Destination"))
        let sourceID = UUID()
        let source = try await library.savePersonalNote(noteID: sourceID, revisionID: UUID(), baseID: nil,
                                                        title: "Shipment", source: Data("Wednesday is the confirmed deadline.\r\n".utf8))
        let question = "When is the deadline?"
        let passage = ReaderAINoteEvidence.passages(in: source, question: question).first!
        let markdown = "  The deadline is “Wednesday” [[S1]].  \r\n\r\n$$\r\n x^2 + 1\r\n$$\r\n"
        let answer = ReaderAIAnswer(formalMarkdown: markdown, question: question)!
        let review = ReaderAICitationReview(document: answer.document, passage: passage)
        let draft = ReaderAINoteDraft(answer: answer, source: .note(sourceID), review: review)
        let destination = UUID()
        let previewed = try await library.savePersonalNote(noteID: destination, revisionID: UUID(), baseID: nil, title: "Planning",
                                                           source: Data("Original user note 👩‍💻\r\n".utf8))
        let lastEdit = previewed.source + Data("\r\nLocally edited before confirming.\r\n".utf8)
        let latest = try await library.savePersonalNote(noteID: destination, revisionID: UUID(), baseID: previewed.id,
                                                        title: "Updated plan", source: lastEdit)
        let operation = UUID()
        let saved = try await library.appendAIAnswer(draft, to: destination, operation: operation)
        let savedAnswer = saved.revision.aiAnswerBlocks!.last!
        precondition(saved.appended && saved.revision.parents == [latest.id] && saved.revision.title == latest.title)
        precondition(saved.revision.source.starts(with: lastEdit) && saved.revision.source[savedAnswer.noteBytes].elementsEqual(markdown.utf8))
        let reference = savedAnswer.references.first!
        let original = try await library.citedNote(for: reference.target)
        precondition(original.revision.id == source.id && reference.source == .note(sourceID))

        let after = try await library.savePersonalNote(noteID: destination, revisionID: UUID(), baseID: saved.revision.id,
                                                       title: latest.title, source: saved.revision.source + Data("\nPersonal follow-up".utf8))
        let retry = try await library.appendAIAnswer(draft, to: destination, operation: operation)
        precondition(!retry.appended && retry.revision.id == saved.revision.id)
        let notes = try await library.personalNotes()
        precondition(notes.first(where: { $0.id == destination })?.current.id == after.id)
        precondition(notes.first(where: { $0.id == sourceID })?.current == source)
        do {
            _ = try await library.appendAIAnswer(draft, to: sourceID, operation: operation)
            preconditionFailure("A receipt was reused in a different destination note")
        } catch ReaderFailure.invalidCloudData {}

        let conflicted = try await library.savePersonalNote(noteID: destination, revisionID: UUID(), baseID: latest.id,
                                                            title: latest.title, source: Data("Concurrent editing branch".utf8))
        do {
            _ = try await library.appendAIAnswer(draft, to: destination, operation: UUID())
            preconditionFailure("The picker silently appended to one of two conflicting note versions")
        } catch ReaderNoteError.versionsChanged {}
        let versions = try await library.personalNotes().first(where: { $0.id == destination })?.versions ?? []
        precondition(Set(versions.map(\.id)) == [after.id, conflicted.id])
        let fence = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                       title: "Unclosed fence", source: Data("Intro\n\n```\nlet value = 1\n".utf8))
        do {
            _ = try await library.appendAIAnswer(draft, to: fence.noteID, operation: UUID())
            preconditionFailure("The answer was appended inside an unclosed Markdown fence")
        } catch ReaderAIAnswer.InsertionError.openCodeFence(let line) { precondition(line == 3) }
        print("Picked note appends used its latest saved bytes, kept cross-note citations, and rejected unsafe or conflicting destinations")
    }

    @MainActor
    private static func checkBookExcerpts(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Excerpt Library"))
        func makeSourcePDF(_ name: String, text: String, more: [String] = [],
                           permissions: [CFString: Any]? = nil) throws -> URL {
            let url = root.appending(path: name)
            var bounds = CGRect(x: 0, y: 0, width: 380, height: 260)
            guard let pdf = CGContext(url as CFURL, mediaBox: &bounds, permissions as CFDictionary?) else {
                throw CocoaError(.fileWriteUnknown)
            }
            for pageText in [text] + more {
                pdf.beginPDFPage(nil)
                pdf.textPosition = CGPoint(x: 25, y: 205)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: pageText)), pdf)
                pdf.endPDFPage()
            }
            pdf.closePDF()
            return url
        }
        let text = "Literal [link](https://example.invalid) and Café."
        let url = try makeSourcePDF("Excerpt.pdf", text: text)
        let original = try await library.importBook(from: url)
        let pages = ReaderPDFAnchor.originalPages(count: 1)
        let native = PDFDocument(url: url)!
        let passage = ReaderAIPDFCitation.currentPage(in: native, index: 0, fingerprint: original.id, pageIDs: pages)!.passage
        let draft = ReaderNoteExcerptDraft(book: original, revision: nil, target: passage.citation!, quote: passage.text,
                                           annotationID: "fixture-pdf-annotation")
        let id = UUID()
        let note = try await library.saveExcerpt(draft, comment: "My comment", to: nil, title: "Book extracts", operation: id)
        let replay = try await library.saveExcerpt(draft, comment: "My comment", to: nil, title: "Book extracts", operation: id)
        precondition(note == replay && note.excerpts?.first?.draft == draft)
        precondition(ReaderMarkdownDocument(note.markdown).blocks.flatMap(\.runs).allSatisfy { $0.link == nil })
        let excerptHits = try await library.searchPersonalNotes(draft.quote, visibleRevisions: [note.id])
        let excerptHit = excerptHits.first(where: { $0.id.target == .excerpt(id) })
        precondition(excerptHit?.sourceBytes(in: note) == note.excerpts?.first?.noteBytes)

        let epub = try makeEPUB(in: root, name: "Excerpt EPUB")
        let ebook = try await library.importBook(from: epub)
        let publication = try ReaderEPUBPackage(file: epub)
        let chapter = try publication.chapter(at: 0)
        let content = ReaderAICurrentText.reflow(in: chapter, within: 0..<chapter.text.length, at: 0,
                                                revision: ebook.id, spineID: publication.spine[0].resource.id,
                                                sectionCount: publication.spine.count, label: "Chapter")!.passage
        let ebookDraft = ReaderNoteExcerptDraft(book: ebook, revision: nil, target: content.citation!, quote: content.text,
                                               annotationID: "fixture-ebook-annotation")
        let joined = try await library.saveExcerpt(ebookDraft, comment: "", to: note.noteID, title: "", operation: UUID())
        precondition(joined.source.starts(with: note.source) && joined.excerpts?.map(\.draft) == [draft, ebookDraft])
        let answer = ReaderAIAnswer(formalMarkdown: "The selection is documented [[S1]]. Compare the same passage [[S1]].",
                                    question: "What does this show?")!
        let review = ReaderAICitationReview(document: answer.document, passage: passage)
        let aiDraft = ReaderAINoteDraft(answer: answer, source: draft.source, review: review)
        let answered = try await library.appendAIAnswer(aiDraft, to: note.noteID, baseID: joined.id, operation: UUID()).revision
        precondition(answered.excerpts == joined.excerpts && answered.aiAnswerBlocks?.first?.references.first?.target == draft.target)
        let prefix = Data("Personal observations\n\n".utf8)
        let edited = try await library.savePersonalNote(noteID: note.noteID, revisionID: UUID(), baseID: answered.id,
                                                        title: answered.title, source: prefix + answered.source)
        precondition(edited.excerpts?.map(\.id) == joined.excerpts?.map(\.id))
        precondition(edited.excerpts?.first?.noteBytes.lowerBound == prefix.count)
        let peer = ReaderLibrary(root: root.appending(path: "Excerpt Peer"))
        let revisions = try [edited, answered, joined, note].map {
            try remote($0, kind: .noteRevision, id: $0.id.uuidString, version: $0.id.uuidString)
        }
        _ = try await peer.applyCloudCatalogPage(revisions, account: "excerpts", checkpoint: Data([1]))
        let replica = try await peer.personalNotes().first!.current
        precondition(replica.excerpts == edited.excerpts && replica.aiAnswerBlocks == edited.aiAnswerBlocks)
        let resolved = try await library.citedBookEdition(for: replica.excerpts!.last!.draft.citation)
        precondition(resolved.file.fingerprint == ebook.id && resolved.content == .original)
        precondition(ebookDraft.target.reflowRange(in: chapter, revision: resolved.file.fingerprint) != nil)

        let permissions: [CFString: Any] = [kCGPDFContextOwnerPassword: "fixture-owner",
                                           kCGPDFContextUserPassword: "fixture-reader", kCGPDFContextAccessPermissions: 0]
        let restricted = try makeSourcePDF("Excerpt Restricted.pdf", text: "Restricted original text.", permissions: permissions)
        let protected = try await library.importBook(from: restricted)
        let target = ReaderAICitationTarget(label: "Page 1", anchor: .pdfPosition(fingerprint: protected.id,
                                                                                pageID: pages[0], rect: nil), text: "")
        let position = ReaderNoteExcerptDraft(book: protected, revision: nil, target: target, quote: "")
        let location = try await library.saveExcerpt(position, comment: "Personal follow-up", to: note.noteID, title: "", operation: UUID())
        precondition(location.excerpts?.last?.draft.quote == "" && !location.markdown.contains("Restricted original text."))
        let locked = PDFDocument(url: restricted)!
        precondition(locked.unlock(withPassword: "fixture-reader") && !locked.allowsCopying)
        guard let reopened = ReaderAIPDFCitation.resolvePosition(target, in: locked, fingerprint: protected.id, pageIDs: pages),
              reopened.rect == nil, locked.index(for: reopened.page) == 0 else {
            throw ReaderFailure.storage("The protected position did not reopen its original page.")
        }
        let forgedTarget = ReaderAICitationTarget(label: "Page 1", anchor: .pdf(fingerprint: protected.id, pages: [
            .init(pageID: pages[0], ranges: [0..<5]),
        ]), text: "Denied")
        let forged = ReaderNoteExcerptDraft(book: protected, revision: nil, target: forgedTarget, quote: "Denied")
        do {
            _ = try await library.saveExcerpt(forged, comment: "", to: nil, title: "", operation: UUID())
            preconditionFailure("Copy-restricted PDF text was saved")
        } catch ReaderAINoteCitationError.protectedPDF {}
        do {
            _ = try await library.findExcerptInCurrentEdition(location.excerpts!.last!.id, in: location) { _ in
                preconditionFailure("A local encrypted file requested a download")
            }
            preconditionFailure("An encrypted PDF opened without a password")
        } catch ReaderAINoteCitationError.protectedPDF {}

        let editionFile = try makeSourcePDF("Current Excerpt.pdf", text: "New introduction.",
                                            more: [text + " First context.", text + " Second context.", text.lowercased()])
        let revisedPages = pages + (0..<3).map { _ in UUID().uuidString }
        let firstEdition = try await library.savePDFRevision(from: editionFile, bookID: original.id,
                                                             expectedParent: nil, pages: revisedPages)
        let unavailable: @Sendable (ReaderLibrary.OfflineFile) async throws -> Void = { _ in
            preconditionFailure("A local test file requested a download")
        }
        let search = try await library.findExcerptInCurrentEdition(id, in: location, download: unavailable)
        precondition(search.matches.map(\.target.label) == ["Page 2", "Page 3"])
        precondition(search.matches[0].context.contains("First context.") && search.matches[1].context.contains("Second context."))
        let beforeConfirmation = try await library.excerptCitation(id, in: location)
        precondition(beforeConfirmation == draft.citation)
        let anotherEdition = try await library.savePDFRevision(from: editionFile, bookID: original.id,
                                                               expectedParent: firstEdition.id, pages: revisedPages)
        do {
            _ = try await library.confirmNoteSource(search.matches[1].id, in: search)
            preconditionFailure("A search was accepted after the current PDF revision changed")
        } catch ReaderAINoteCitationError.editionUnavailable {}
        let refreshed = try await library.findExcerptInCurrentEdition(id, in: location, download: unavailable)
        let linked = try await library.confirmNoteSource(refreshed.matches[1].id, in: refreshed)
        let linkedOriginal = try await library.excerptCitation(id, in: linked, original: true)
        let linkedCurrent = try await library.excerptCitation(id, in: linked)
        precondition(linked.source == location.source && linked.excerpts?.first?.draft == draft && linkedOriginal == draft.citation)
        precondition(linkedCurrent.source == .book(original.generation, revision: anotherEdition.id.lowercased()))
        guard case .pdf(let fingerprint, let matchedPages) = linkedCurrent.target.anchor else { preconditionFailure() }
        precondition(fingerprint == anotherEdition.file.fingerprint && matchedPages.map(\.pageID) == [revisedPages[2]])
        let epubSearch = try await library.findExcerptInCurrentEdition(joined.excerpts!.last!.id, in: linked, download: unavailable)
        precondition(epubSearch.matches.count == 1)
        let reflowMatch = epubSearch.matches[0].target
        precondition(reflowMatch.reflowRange(in: chapter, revision: ebook.id, requiringExactAnchor: true) != nil)
        let changed = try await library.savePersonalNote(noteID: linked.noteID, revisionID: UUID(), baseID: linked.id,
                                                         title: linked.title, source: Data("Follow-up.\n\n".utf8) + linked.source)
        do {
            _ = try await library.confirmNoteSource(epubSearch.matches[0].id, in: epubSearch)
            preconditionFailure("A search was accepted after its note revision changed")
        } catch ReaderNoteError.versionsChanged {}
        let recovered = try await library.excerptCitation(id, in: changed)
        precondition(recovered == linkedCurrent)
        let records = try [changed, linked, location].map {
            try remote($0, kind: .noteRevision, id: $0.id.uuidString, version: $0.id.uuidString)
        }
        _ = try await peer.applyCloudCatalogPage(records, account: "excerpts", checkpoint: Data([2]))
        let synced = try await peer.personalNotes().first!.current
        let syncedSource = try await peer.excerptCitation(id, in: synced)
        precondition(synced == changed && syncedSource == linkedCurrent)

        let block = changed.aiAnswerBlocks!.first!
        precondition(block.references.count == 2 && block.references.allSatisfy { $0.number == 1 })
        let key = ReaderAINoteSourceBinding.Key(operation: block.operation, number: 1)
        let aiResults = try await library.findNoteSourceInCurrentEdition(.answer(key), in: changed, download: unavailable)
        precondition(aiResults.matches.map(\.target.label) == ["Page 2", "Page 3"])
        let answerBound = try await library.confirmNoteSource(aiResults.matches[1].id, in: aiResults)
        precondition(answerBound.source == changed.source && answerBound.aiAnswerBlocks == changed.aiAnswerBlocks)
        precondition(answerBound.aiCitation(key, original: true) == draft.citation)
        precondition(answerBound.aiCitation(key) == linkedCurrent && answerBound.aiSourceBindings?.count == 1)
        let archived = try await library.freezeBackup()
        let restored = ReaderLibrary(root: root.appending(path: "Restored AI Source Binding"))
        let published = try await ReaderBackupArchive.create(from: archived)
        let restore = try await restored.previewRestore(ReaderBackupArchive.read(published.url))
        try await restored.restoreBackup(restore, replaceConflicts: false)
        let reloaded = try await restored.personalNotes().first!.current
        precondition(reloaded.aiCitation(key) == linkedCurrent && reloaded.aiCitation(key, original: true) == draft.citation)

        let originalFile = try await library.file(for: original)
        try FileManager.default.removeItem(at: originalFile)
        let missing: @Sendable (ReaderLibrary.OfflineFile) async throws -> Void = { _ in throw ReaderFailure.missingBook }
        do {
            _ = try await library.findNoteSourceInCurrentEdition(.answer(key), in: answerBound, download: missing)
            preconditionFailure("A paraphrase acquired an original passage without evidence")
        } catch ReaderNoteSourceSearch.Failure.originalTextUnavailable {}
        do {
            _ = try await library.findNoteSourceInCurrentEdition(.answer(key), in: answerBound,
                                                                suppliedText: text.lowercased(), download: unavailable)
            preconditionFailure("Text with a different digest was accepted for the original passage")
        } catch ReaderNoteSourceSearch.Failure.textDoesNotMatch {}
        let supplied = try await library.findNoteSourceInCurrentEdition(.answer(key), in: answerBound,
                                                                       suppliedText: passage.text, download: unavailable)
        precondition(supplied.matches.map(\.target) == aiResults.matches.map(\.target))
        let rebound = try await library.confirmNoteSource(supplied.matches[0].id, in: supplied)
        precondition(rebound.aiCitation(key)?.target.label == "Page 2" && rebound.aiCitation(key, original: true) == draft.citation)
        print("AI note source search verified the old passage or supplied text, preserved duplicate markers, and survived backup")
        print("Current edition search offered exact duplicate PDF matches, kept the original source, and rejected stale confirmation")
        print("Book excerpts retained PDF and EPUB anchors, escaped markup, synced edits, and saved copy-restricted positions without text")
    }

    @MainActor
    private static func checkScannedBookExcerpts(in root: URL) async throws {
        let file = root.appending(path: "Scanned Excerpt.pdf")
        let phrases = ["Alpha scan begins.", "", "Beta scan ends."]
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        let output = CGContext(file as CFURL, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 64, nil)
        for phrase in phrases {
            let bitmap = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
            bitmap.textPosition = CGPoint(x: 52, y: 225)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: phrase, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])), bitmap)
            output.beginPDFPage(nil)
            output.draw(bitmap.makeImage()!, in: box)
            output.endPDFPage()
        }
        output.closePDF()
        let document = PDFDocument(url: file)!
        let pageIDs = ReaderPDFAnchor.originalPages(count: phrases.count)
        let layouts = try Dictionary(uniqueKeysWithValues: pageIDs.enumerated().map { index, pageID in
            let page = document.page(at: index)!
            precondition(page.numberOfCharacters == 0)
            let lines = try ReaderPDFRecognition.recognize(source: file, target: .init(pageID: pageID, index: index, region: nil),
                                                          languages: ["en-US"])
            precondition(lines.map(\.text).joined() == phrases[index], "Unexpected scan text \(lines.map(\.text))")
            return (index, ReaderPDFOCRSelection.Page(rotation: page.rotation, bounds: page.bounds(for: .cropBox),
                                                       lines: lines, complete: true))
        })
        let first = layouts[0]!.lines[0]
        let last = layouts[2]!.lines[0]
        let start = ReaderPDFOCRSelection.Endpoint(page: 0, line: first.id, offset: 0)
        let end = ReaderPDFOCRSelection.Endpoint(page: 2, line: last.id, offset: last.text.utf16.count)
        let selection = ReaderPDFOCRSelection(from: end, to: start, pages: layouts)!
        let library = ReaderLibrary(root: root.appending(path: "Scanned Excerpt Library"))
        let book = try await library.importBook(from: file)
        let oldRevision = try await library.savePDFRevision(from: file, bookID: book.id, expectedParent: nil, pages: pageIDs)
        let passage = ReaderAIPDFCitation.captureOCR(selection, in: document, fingerprint: oldRevision.file.fingerprint,
                                                     pageIDs: pageIDs)!
        let target = passage.citation!
        let expected = [phrases[0], phrases[2]].joined(separator: "\n")
        precondition(passage.text.utf8.elementsEqual(expected.utf8))
        precondition(target.ocrPages?.map(\.pageID) == [pageIDs[0], pageIDs[2]])
        precondition(target.ocrPages?.map(\.regions) == selection.fragments.map(\.regions))

        let draft = ReaderNoteExcerptDraft(book: book, revision: oldRevision.id, target: target, quote: passage.text)
        let operation = UUID()
        let note = try await library.saveExcerpt(draft, comment: "", to: nil, title: "Scanned Excerpt", operation: operation)
        let replay = try await library.saveExcerpt(draft, comment: "", to: nil, title: note.title, operation: operation)
        precondition(note == replay && note.excerpts?.first?.draft == draft)
        let singleEnd = ReaderPDFOCRSelection.Endpoint(page: 0, line: first.id, offset: first.text.utf16.count)
        let single = ReaderPDFOCRSelection(from: start, to: singleEnd, pages: layouts)!
        let singlePassage = ReaderAIPDFCitation.captureOCR(single, in: document, fingerprint: oldRevision.file.fingerprint,
                                                           pageIDs: pageIDs)!
        let singleDraft = ReaderNoteExcerptDraft(book: book, revision: oldRevision.id, target: singlePassage.citation!,
                                                 quote: singlePassage.text)
        let appended = try await library.saveExcerpt(singleDraft, comment: "", to: note.noteID, title: "", operation: UUID())
        precondition(singleDraft.target.ocrContinuation == nil && appended.excerpts?.map(\.draft) == [draft, singleDraft])

        struct LegacyTarget: Codable {
            let anchor: ReaderAICitationTarget.Anchor
            let label: String
            let digest: String
        }
        let legacy = try JSONDecoder().decode(LegacyTarget.self, from: JSONEncoder().encode(target))
        let firstPageOnly = try JSONDecoder().decode(ReaderAICitationTarget.self, from: JSONEncoder().encode(legacy))
        precondition(firstPageOnly.anchor == target.anchor && firstPageOnly.matches(expected) && firstPageOnly.ocrContinuation == nil)
        let legacyPage = ReaderAIPDFCitation.resolveOCR(firstPageOnly, in: document, fingerprint: book.id, pageIDs: pageIDs)
        precondition(legacyPage?.count == 1 && legacyPage?.first?.page === document.page(at: 0))

        let invalid = ReaderAICitationTarget(label: target.label, anchor: target.anchor, text: expected,
            ocrContinuation: [.init(pageID: pageIDs[2], regions: [CGRect(x: -10, y: 20, width: 2, height: 8)])])
        let invalidDraft = ReaderNoteExcerptDraft(book: book, revision: oldRevision.id, target: invalid, quote: expected)
        do {
            _ = try await library.saveExcerpt(invalidDraft, comment: "", to: nil, title: "Invalid", operation: UUID())
            preconditionFailure("A malformed second OCR page was saved")
        } catch ReaderAINoteCitationError.passageUnavailable {}
        precondition(ReaderAIPDFCitation.resolveOCR(target, in: document, fingerprint: book.id, pageIDs: pageIDs.reversed()) == nil)

        let newerFile = root.appending(path: "Edited Scanned Excerpt.pdf")
        let edit = PDFDocument(url: file)!
        edit.removePage(at: 2)
        precondition(edit.write(to: newerFile))
        let newer = try await library.savePDFRevision(from: newerFile, bookID: book.id, expectedParent: oldRevision.id,
                                                       pages: Array(pageIDs.prefix(2)))
        _ = try await library.savePDFRecognitionPage(layouts[0]!.lines, pageID: pageIDs[0], fingerprint: newer.file.fingerprint,
                                                     for: book.generation)
        let recognized = try await library.findExcerptInCurrentEdition(appended.excerpts!.last!.id, in: appended) { _ in
            preconditionFailure("The local scanned file requested a download")
        }
        precondition(recognized.matches.count == 1 && recognized.matches.first?.target.ocrPages?.first?.pageID == pageIDs[0])
        _ = try await library.savePDFRecognitionPage(layouts[0]!.lines, pageID: pageIDs[0], fingerprint: oldRevision.file.fingerprint,
                                                     for: book.generation)
        let scanAnswer = ReaderAIAnswer(formalMarkdown: "The scanned passage is cited here [[S1]].", question: "What is recorded?")!
        let scanReview = ReaderAICitationReview(document: scanAnswer.document, passage: singlePassage)
        let scanDraft = ReaderAINoteDraft(answer: scanAnswer, source: singleDraft.source, review: scanReview)
        let scanID = UUID()
        let scanNote = try await library.savePersonalNote(noteID: scanID, revisionID: scanID, baseID: nil,
                                                          title: "AI Scan Source", source: scanAnswer.source,
                                                          aiAnswer: scanDraft.block(operation: scanID, noteBytes: 0..<scanAnswer.source.count))
        let scanSearch = try await library.findNoteSourceInCurrentEdition(.answer(.init(operation: scanID, number: 1)),
                                                                           in: scanNote) { _ in
            preconditionFailure("The local scanned citation requested a download")
        }
        precondition(scanSearch.matches.map(\.target) == recognized.matches.map(\.target))

        func verify(_ reference: ReaderSourceCitation, in replica: ReaderLibrary) async throws {
            let edition = try await replica.citedBookEdition(for: reference)
            precondition(edition.content == .pdf(oldRevision) && !edition.isCurrent && edition.book.pdfRevisionID == newer.id)
            let original = try await replica.file(for: oldRevision)
            try await ReaderLibrary.verifyCitedBookFile(original, identity: edition.file)
            let reopened = PDFDocument(url: original)!
            let pages = ReaderAIPDFCitation.resolveOCR(reference.target, in: reopened, fingerprint: edition.file.fingerprint,
                                                        pageIDs: oldRevision.pages)
            precondition(pages?.map { reopened.index(for: $0.page) } == [0, 2])
            precondition(pages?.map(\.regions) == selection.fragments.map(\.regions))
        }
        try await verify(draft.citation, in: library)

        let peer = ReaderLibrary(root: root.appending(path: "Scanned Excerpt Peer"))
        let legacyBase = try noteReplacingOCRContinuation(appended, with: nil)
        let legacyEdit = try ReaderNoteRevision(noteID: appended.noteID, parents: [legacyBase], title: "Edited on iPad",
                                                source: Data("旧版编辑。\n\n".utf8) + legacyBase.source)
        precondition(legacyEdit.excerpts?.first?.draft.target.ocrContinuation == nil)
        let legacyRecord = try remote(legacyEdit, kind: .noteRevision, id: legacyEdit.id.uuidString,
                                      version: legacyEdit.id.uuidString)
        _ = try await peer.applyCloudCatalogPage([legacyRecord], account: "ocr-excerpts", checkpoint: Data([1]))
        let beforeAncestors = try await peer.excerptCitation(operation, in: legacyEdit)
        precondition(beforeAncestors.target.ocrPages?.count == 1)
        let records = try [note, appended].reversed().map {
            try remote($0, kind: .noteRevision, id: $0.id.uuidString, version: $0.id.uuidString)
        }
        _ = try await peer.applyCloudCatalogPage(records, account: "ocr-excerpts", checkpoint: Data([2]))
        let replica = try await peer.personalNotes().first!.current
        precondition(replica == legacyEdit)
        let recovered = try await peer.excerptCitation(operation, in: replica)
        precondition(recovered == draft.citation)
        let removed = try ReaderNoteRevision(noteID: replica.noteID, parents: [replica], title: replica.title,
                                             source: Data("Excerpt removed.".utf8))
        do {
            _ = try await peer.excerptCitation(operation, in: removed)
            preconditionFailure("A removed excerpt was brought back from note history")
        } catch ReaderNoteError.unavailable {}
        do {
            _ = try await peer.citedBookEdition(for: recovered)
            preconditionFailure("Missing source was treated as an available PDF")
        } catch ReaderAINoteCitationError.sourceUnavailable {}
        let edition = try await library.citedBookEdition(for: draft.citation)
        let catalog = try [
            remote(edition.book, kind: .book, id: book.id, version: UUID().uuidString),
            remote(oldRevision, kind: .pdfRevision, id: oldRevision.id, version: UUID().uuidString),
            remote(newer, kind: .pdfRevision, id: newer.id, version: UUID().uuidString),
        ]
        _ = try await peer.applyCloudCatalogPage(catalog, account: "ocr-excerpts", checkpoint: Data([3]))
        _ = try await peer.installCloudRevision(file, for: oldRevision)
        try await verify(recovered, in: peer)

        try await checkMixedVersionOCRAppends(in: root, base: appended, original: note)
        _ = try await library.applyCloudCatalogPage([legacyRecord], account: "legacy-ocr-edit", checkpoint: Data([1]))
        let archive = try await ReaderBackupArchive.create(from: library.freezeBackup())
        defer { try? FileManager.default.removeItem(at: archive.url) }
        let restored = ReaderLibrary(root: root.appending(path: "Scanned Excerpt Restore"))
        let preview = try await restored.previewRestore(ReaderBackupArchive.read(archive.url))
        try await restored.restoreBackup(preview, replaceConflicts: false)
        let restoredEdit = try await restored.personalNotes().first!.current
        precondition(restoredEdit == legacyEdit)
        let restoredCitation = try await restored.excerptCitation(operation, in: restoredEdit)
        precondition(restoredCitation == draft.citation)
        try await verify(restoredCitation, in: restored)
        print("Scanned PDF excerpts recovered page regions after a legacy edit, out-of-order catalog replay and backup restore")
    }

    private static func noteReplacingOCRContinuation(_ revision: ReaderNoteRevision,
                                                      with continuation: [ReaderAIPDFOCRPageRegions]?) throws -> ReaderNoteRevision {
        let encoder = JSONEncoder()
        var payload = try JSONSerialization.jsonObject(with: encoder.encode(revision)) as! [String: Any]
        var excerpts = payload["excerpts"] as! [[String: Any]]
        var draft = excerpts[0]["draft"] as! [String: Any]
        var target = draft["target"] as! [String: Any]
        target["ocrContinuation"] = try continuation.map {
            try JSONSerialization.jsonObject(with: encoder.encode($0))
        }
        draft["target"] = target
        excerpts[0]["draft"] = draft
        payload["excerpts"] = excerpts
        let updated = try JSONDecoder().decode(ReaderNoteRevision.self, from: JSONSerialization.data(withJSONObject: payload))
        try updated.validate()
        return updated
    }

    private static func checkMixedVersionOCRAppends(in root: URL, base: ReaderNoteRevision,
                                                   original: ReaderNoteRevision) async throws {
        let excerpt = base.excerpts!.first!
        let legacy = try noteReplacingOCRContinuation(base, with: nil)
        func append(_ text: String, to parent: ReaderNoteRevision) throws -> ReaderNoteRevision {
            let answer = ReaderAIAnswer(formalMarkdown: text, question: "Scan")!
            let review = ReaderAICitationReview(document: answer.document, passage: nil)
            let draft = ReaderAINoteDraft(answer: answer, source: .note(parent.noteID), review: review)
            let id = UUID()
            let result = try answer.appending(to: parent.markdown)
            return try ReaderNoteRevision(id: id, noteID: parent.noteID, parents: [parent], title: parent.title,
                                          source: Data(result.markdown.utf8),
                                          aiAnswer: draft.block(operation: id, noteBytes: result.answerBytes), appendingTo: parent)
        }
        let oldAppend = try append("Written on an old reader.", to: legacy)
        let newAppend = try append("Written on a new reader.", to: base)
        let snapshot = try ReaderNoteAppendGraph([oldAppend, newAppend, base, original]).versions.first!
        precondition(snapshot.parents.count == 2 && snapshot.excerpts?.first?.draft.target.ocrContinuation == nil)
        let continuation = excerpt.draft.target.ocrContinuation!
        let rich = try noteReplacingOCRContinuation(snapshot, with: continuation)
        let peer = ReaderLibrary(root: root.appending(path: "Mixed OCR Append Peer"))

        func record(_ revision: ReaderNoteRevision, version: String = UUID().uuidString) throws -> ReaderRemoteRecord {
            try remote(revision, kind: .noteRevision, id: revision.id.uuidString, version: version)
        }

        _ = try await peer.applyCloudCatalogPage([try record(oldAppend), try record(newAppend), try record(base), try record(original)],
                                                  account: "mixed-ocr", checkpoint: Data([1]))
        let combined = try await peer.personalNotes().first!.current
        precondition(combined == snapshot && combined.aiAnswerBlocks?.count == 2)
        let recovered = try await peer.excerptCitation(excerpt.id, in: combined)
        precondition(recovered == excerpt.draft.citation)

        // Older and newer releases can both emit the same deterministic snapshot.
        _ = try await peer.applyCloudCatalogPage([try record(rich), try record(snapshot)],
                                                  account: "mixed-ocr", checkpoint: Data([2]))
        let pending = try await peer.pendingCloudChanges()
        precondition(!pending.contains { $0.kind == .noteRevision && $0.id == snapshot.id.uuidString })
        let historical = try await peer.excerptCitation(excerpt.id, in: snapshot)
        precondition(historical == excerpt.draft.citation)

        let page = continuation[0]
        let different = [ReaderAIPDFOCRPageRegions(pageID: page.pageID,
            regions: page.regions.map { $0.offsetBy(dx: 1, dy: 0) })]
        let conflicting = try noteReplacingOCRContinuation(snapshot, with: different)
        do {
            _ = try await peer.applyCloudCatalogPage([try record(conflicting)], account: "mixed-ocr", checkpoint: Data([3]))
            preconditionFailure("A conflicting OCR rectangle replaced a verified snapshot")
        } catch ReaderNoteError.operationConflict(let id) { precondition(id == snapshot.id.uuidString) }
        let checkpoint = try await peer.cloudCheckpoint("mixed-ocr")
        precondition(checkpoint == Data([2]))
        let file = root.appending(path: "Mixed OCR Attachment.txt")
        try Data("attachment during catalog recovery".utf8).write(to: file)
        let withAttachment = try await peer.appendNoteAttachment(ReaderImportSource(file), to: snapshot)
        precondition(withAttachment.excerpts?.first?.draft.target.ocrContinuation == continuation)
        print("Mixed-version AI appends converged and compatible OCR snapshots retained page regions without masking conflicts")
    }

    private static func checkHistoricalNoteCitation(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Cited Note Mac"))
        let peerRoot = root.appending(path: "Cited Note iPad")
        let peer = ReaderLibrary(root: peerRoot)
        let noteID = UUID()
        let filler = String(repeating: "Unrelated material appears in the opening of the note.\r\n\r\n", count: 230)
        let paragraph = "Confirmed deadline: **Wednesday** 🧾.\r\n"
        let markdown = filler + paragraph
        let revision = try await library.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: nil,
                                                          title: "Shipment", source: Data(markdown.utf8))
        let question = "What is the confirmed deadline?"
        let evidence = ReaderAINoteEvidence.passages(in: revision, question: question)
        guard let index = evidence.firstIndex(where: { $0.text.contains("Confirmed deadline") }),
              let target = evidence[index].citation, case .note(let anchor) = target.anchor else {
            throw ReaderFailure.storage("Note search did not retrieve the saved deadline beyond the opening text.")
        }
        precondition(filler.count > 12_000 && evidence.count <= 4)
        precondition(anchor.noteID == noteID && anchor.revisionID == revision.id && anchor.revisionDigest == revision.sourceDigest)
        let prompt = ReaderAIQuestion(source: .init(title: revision.title, noteMarkdown: revision.markdown),
                                      question: question, selection: nil,
                                      history: [.init(question: "Old deadline", excerpt: "Previous source excerpt", answer: "Previous answer")],
                                      notePassages: evidence)!
        let marker = ReaderAICitationReview.marker(for: index + 1)
        precondition(prompt.messages.last!.content.contains("Source text \(marker)"))
        precondition(prompt.messages.last!.content.contains(paragraph))
        precondition(!prompt.messages.contains(where: { $0.content.contains("Previous source excerpt") }))
        let answer = ReaderAIAnswer(formalMarkdown: "The deadline is “Wednesday” \(marker).", question: question)!
        let review = ReaderAICitationReview(document: answer.document, passages: prompt.citationPassages)
        let source = ReaderAIConversationSource.note(noteID)
        let history = try await library.aiConversation(source)
        let turn = ReaderAIRecordedTurn(id: UUID(), source: source, generation: history.generation, parentID: nil,
                                        createdAt: .now, question: question, answer: answer.markdown, citations: review)
        precondition(turn.isValid && review.verifiedReferences.map(\.target) == [target])
        var wrongTurn = turn
        wrongTurn.source = .note(UUID())
        precondition(!wrongTurn.isValid)
        _ = try await library.saveAIConversationTurn(turn)
        let draft = ReaderAINoteDraft(answer: answer, source: source, review: review)
        let appended = try await library.appendAIAnswer(draft, to: noteID, baseID: revision.id, operation: UUID()).revision
        let updated = Data(("Moved material\r\n\r\n" + filler + paragraph.replacingOccurrences(of: "Wednesday", with: "Friday")).utf8)
            + appended.source.dropFirst(revision.source.count)
        let edited = try await library.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: appended.id,
                                                        title: revision.title, source: updated)
        let cleared = try await library.closeAIConversation(source, generation: history.generation)
        precondition(cleared.turns.isEmpty)
        guard let saved = edited.aiAnswerBlocks?.last?.references.first else {
            throw ReaderFailure.storage("Editing the cited note lost the saved answer's source.")
        }
        precondition(saved.target == target && saved.source == source)
        @Sendable func deliver(_ revisions: [ReaderNoteRevision], at cursor: UInt8) async throws {
            let page = try revisions.map { try remote($0, kind: .noteRevision, id: $0.id.uuidString, version: $0.id.uuidString) }
            _ = try await peer.applyCloudCatalogPage(page, account: "cited-notes", checkpoint: Data([cursor]))
        }
        try await deliver([edited], at: 1)
        do {
            _ = try await peer.prepareCitedNote(for: saved.target) { throw CKError(.networkUnavailable) }
            preconditionFailure("A citation silently opened the current note while its saved revision was missing")
        } catch ReaderAINoteCitationError.noteUnavailable {}
        do {
            _ = try await peer.prepareCitedNote(for: saved.target) { try await deliver([appended], at: 2) }
            preconditionFailure("A citation accepted a different revision containing the same passage")
        } catch ReaderAINoteCitationError.noteUnavailable {}
        let canceled = Task {
            try await peer.prepareCitedNote(for: saved.target) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            _ = try await canceled.value
            preconditionFailure("A canceled catalog pull completed navigation")
        } catch is CancellationError {}
        let restored = try await peer.prepareCitedNote(for: saved.target) {
            try await deliver([revision], at: 3)
            throw CKError(.networkUnavailable)
        }
        let current = try await peer.personalNotes().first!.current
        precondition(current.id == edited.id && restored.revision.id == revision.id)
        let rawSpan = restored.sourceRange!
        precondition((restored.revision.markdown as NSString).substring(with: rawSpan) == paragraph)
        let projection = ReaderMarkdownDocument(restored.revision.markdown)
        let highlight = projection.visibleRange(overlapping: rawSpan)!
        precondition((projection.text as NSString).substring(with: highlight) == "Confirmed deadline: Wednesday 🧾.")
        let restarted = try await ReaderLibrary(root: peerRoot).prepareCitedNote(for: saved.target) {
            preconditionFailure("An already verified revision requested a catalog refresh after reopening")
        }
        precondition(restarted.revision.id == restored.revision.id && restarted.sourceBytes == restored.sourceBytes)
        print("Historical note citations refreshed the catalog, rejected a same-text revision, and reopened the exact passage offline")
    }

    @MainActor
    private static func checkHistoricalPDFCitation(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Historical PDF Citation"))
        func makePDF(_ name: String, paragraphs: [String]) -> URL {
            let file = root.appending(path: name)
            var bounds = CGRect(x: 0, y: 0, width: 350, height: 250)
            let pdf = CGContext(file as CFURL, mediaBox: &bounds, nil)!
            for paragraph in paragraphs {
                pdf.beginPDFPage(nil)
                pdf.textPosition = CGPoint(x: 40, y: 195)
                CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: paragraph)), pdf)
                pdf.endPDFPage()
            }
            pdf.closePDF()
            return file
        }
        let oldFile = makePDF("Historical Original.pdf", paragraphs: ["Front page", "Only on the deleted page."])
        let book = try await library.importBook(from: oldFile)
        let pages = ReaderPDFAnchor.originalPages(count: 2)
        let oldRevision = try await library.savePDFRevision(from: oldFile, bookID: book.id, expectedParent: nil, pages: pages)
        let latestFile = makePDF("Historical Updated.pdf", paragraphs: ["Replacement front page"])
        let latest = try await library.savePDFRevision(from: latestFile, bookID: book.id, expectedParent: oldRevision.id,
                                                       pages: Array(pages.prefix(1)))
        guard let document = PDFDocument(url: oldFile),
              let passage = ReaderAIPDFCitation.currentPage(in: document, index: 1, fingerprint: oldRevision.file.fingerprint,
                                                           pageIDs: pages)?.passage,
              let target = passage.citation else {
            throw ReaderFailure.storage("Could not capture the historical PDF page in the fixture.")
        }
        let reference = ReaderAINoteReference(id: UUID(), number: 1, answerBytes: 0..<6,
                                             source: .book(book.generation, revision: oldRevision.id.lowercased()), target: target)
        let resolved = try await library.citedBookEdition(for: reference)
        guard resolved.content == .pdf(oldRevision), !resolved.isCurrent, resolved.book.pdfRevisionID == latest.id else {
            throw ReaderFailure.storage("The citation did not resolve to the historical PDF revision.")
        }
        let managed = try await library.file(for: oldRevision)
        try await ReaderLibrary.verifyCitedBookFile(managed, identity: resolved.file)
        guard let reopened = PDFDocument(url: managed),
              let selection = ReaderAIPDFCitation.resolve(target, in: reopened, fingerprint: resolved.file.fingerprint,
                                                          pageIDs: oldRevision.pages),
              selection.pages.map({ reopened.index(for: $0) }) == [1],
              ReaderPDFTranslation.text(for: selection) == passage.text else {
            throw ReaderFailure.storage("The historical PDF did not restore the captured page and text.")
        }
        do {
            try await ReaderLibrary.verifyCitedBookFile(latestFile, identity: resolved.file)
            preconditionFailure("A different file was accepted for the historical PDF revision")
        } catch ReaderAINoteCitationError.invalidFile {}
        let wrong = ReaderAINoteReference(id: reference.id, number: 1, answerBytes: reference.answerBytes,
                                         source: .book(book.generation, revision: latest.id.lowercased()), target: target)
        do {
            _ = try await library.citedBookEdition(for: wrong)
            preconditionFailure("A deleted page was mapped onto a newer PDF revision")
        } catch ReaderAINoteCitationError.passageUnavailable {}
        try await checkCitedPDFDownload(book: book, old: oldRevision, current: latest, reference: reference.citation,
                                        originalFile: oldFile, archivedFile: managed, otherFile: latestFile, in: root)
        try await library.setRemoved(true, for: book.id)
        do {
            _ = try await library.citedBookEdition(for: reference)
            preconditionFailure("A citation reopened a deleted library book")
        } catch ReaderAINoteCitationError.sourceUnavailable {}
        print("Historical PDF citations reopened a deleted page in the original revision and verified its file identity")
    }

    @MainActor
    private static func checkCitedPDFDownload(book: ReaderBook, old: ReaderPDFRevision, current: ReaderPDFRevision,
                                             reference: ReaderSourceCitation, originalFile: URL, archivedFile: URL,
                                             otherFile: URL, in root: URL) async throws {
        let peer = ReaderLibrary(root: root.appending(path: "Cloud-only Cited PDF"))
        var selected = book
        selected.pdfRevisionID = old.id
        let initial = try [
            remote(selected, kind: .book, id: book.id, version: "selected-old"),
            remote(current, kind: .pdfRevision, id: current.id, version: "new-edition"),
        ]
        _ = try await peer.applyCloudCatalogPage(initial, account: "citation-download", checkpoint: Data([1]))
        do {
            _ = try await peer.prepareCitedBookEdition(for: reference, refreshCatalog: {
                throw CKError(.networkUnavailable)
            }) { _ in
                preconditionFailure("A missing revision requested a different file")
            }
            preconditionFailure("An unavailable revision was substituted with a catalogued edition")
        } catch ReaderAINoteCitationError.editionUnavailable {}

        let oldRecord = try remote(old, kind: .pdfRevision, id: old.id, version: "old-edition")
        do {
            _ = try await peer.prepareCitedBookEdition(for: reference, refreshCatalog: {
                _ = try await peer.applyCloudCatalogPage([oldRecord], account: "citation-download", checkpoint: Data([2]))
            }) { request in
                guard case .pdf(let revision) = request, revision == old else {
                    preconditionFailure("The offline citation requested a different edition")
                }
                throw ReaderFailure.cloudFileNotReady
            }
            preconditionFailure("An offline citation was allowed to open without the exact file")
        } catch ReaderAINoteCitationError.fileUnavailable {}

        var changed = book
        changed.pdfRevisionID = current.id
        let update = try remote(changed, kind: .book, id: book.id, version: "selected-new")
        let downloaded = try await peer.prepareCitedBookEdition(for: reference) { request in
            guard case .pdf(let revision) = request, revision == old else {
                preconditionFailure("Retry did not download the cited historical revision")
            }
            _ = try await peer.installCloudRevision(archivedFile, for: revision)
            _ = try await peer.applyCloudCatalogPage([update], account: "citation-download", checkpoint: Data([3]))
        }
        defer { withExtendedLifetime(downloaded.lease) {} }
        precondition(downloaded.edition.content == .pdf(old) && !downloaded.edition.isCurrent)
        precondition(downloaded.edition.book.pdfRevisionID == current.id)
        let actualArchive = try Data(contentsOf: downloaded.file)
        let expectedArchive = try Data(contentsOf: archivedFile)
        precondition(actualArchive == expectedArchive)
        do {
            try await peer.removeDownloadedFile(downloaded.edition.book)
            preconditionFailure("The file was released before citation navigation finished")
        } catch ReaderFailure.bookOpenForReading {}

        let document = PDFDocument(url: originalFile)!
        let pages = ReaderPDFAnchor.originalPages(count: document.pageCount)
        let target = ReaderAIPDFCitation.currentPage(in: document, index: 1, fingerprint: book.id, pageIDs: pages)!.passage.citation!
        let original = ReaderSourceCitation(source: .book(book.generation, revision: nil), target: target)
        do {
            _ = try await peer.prepareCitedBookEdition(for: original) { request in
                guard case .original(let book) = request else { preconditionFailure("Original resolved to a revision") }
                _ = try await peer.installCloudFile(otherFile, for: book)
            }
            preconditionFailure("A different PDF was accepted for an original-file citation")
        } catch ReaderAINoteCitationError.invalidFile {}
        let downloadedOriginal = try await peer.prepareCitedBookEdition(for: original) { request in
            guard case .original(let book) = request else { preconditionFailure("Original resolved to a revision") }
            _ = try await peer.installCloudFile(originalFile, for: book)
        }
        precondition(downloadedOriginal.edition.content == .original && !downloadedOriginal.edition.isCurrent)
        let actualOriginal = try Data(contentsOf: downloadedOriginal.file)
        let expectedOriginal = try Data(contentsOf: originalFile)
        precondition(actualOriginal == expectedOriginal)
        print("Cloud-only citations retried the exact file, verified bytes, and kept the pinned edition after a concurrent change")
    }

    private static func checkNoteEmbeds(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Embedded Note Library"))
        let file = root.appending(path: "Embedded Folio.pdf")
        try makePDF(file, pages: 3)
        let book = try await library.importBook(from: file)
        let pages = ReaderPDFAnchor.originalPages(count: 3)
        func note(_ title: String, _ markdown: String, privateNote: Bool = false) async throws -> ReaderNoteRevision {
            try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: title,
                                               source: Data(markdown.utf8), privateNote: privateNote)
        }
        let originalNote = try await note("Embed from Original PDF", "![[Embedded Folio.pdf#page=3]]")
        let originalCard = ReaderNoteEmbed.matches(in: originalNote.source)[0]
        let revision = try await library.savePDFRevision(from: file, bookID: book.id, expectedParent: nil, pages: pages)
        let target = try await note("Public Atlas", "# Arrival\n\nBody 🧭 for the embedded section.\n\n# Elsewhere\n\nAnother section.")
        let privateSource = try await note("Private Atlas", "A restricted note.", privateNote: true)
        let raw = """
        Before 🧭 ![[Public Atlas#Arrival]] and after [[Public Atlas]].

        ![[Embedded Folio.pdf#page=2]]

        `![[Public Atlas]]` and \\![[Public Atlas]] stay literal.

        ![[Private Atlas]]
        """
        let source = try await note("Embed Origin", raw)
        let parsed = ReaderMarkdownDocument(raw, inlineEmbeds: true)
        let cards = parsed.blocks.compactMap(\.embed)
        precondition(cards.count == 3 && parsed.source == raw)
        precondition(parsed.text.contains("Before 🧭") && parsed.text.contains("and after [[Public Atlas]]"))
        let link = ReaderNoteWikiLink.matches(in: parsed).first!
        precondition((parsed.text as NSString).substring(with: link.display) == "[[Public Atlas]]")
        precondition(source.embedBindings?.count == 2)
        let excerpt = try await library.contentForNoteEmbed(cards[0], from: source, source: raw, trail: [source.noteID])
        guard case .note(let destination, let current, let span) = excerpt else { preconditionFailure("No heading embed") }
        precondition(destination.noteID == target.noteID && current.id == target.id)
        precondition((current.markdown as NSString).substring(with: span) == "# Arrival\n\nBody 🧭 for the embedded section.\n\n")
        let privacy = try await library.contentForNoteEmbed(cards[2], from: source, source: raw, trail: [source.noteID])
        guard case .unavailable = privacy else { preconditionFailure("A normal note displayed private content") }
        let privateLink = try await note("Private Host", "![[Private Atlas]]", privateNote: true)
        let privateCard = ReaderNoteEmbed.matches(in: privateLink.source)[0]
        let privateResult = try await library.contentForNoteEmbed(privateCard, from: privateLink, source: privateLink.markdown,
                                                                  trail: [privateLink.noteID])
        guard case .note(let privateTarget, _, _) = privateResult else { preconditionFailure("Private embed failed") }
        precondition(privateTarget.noteID == privateSource.noteID)
        let cycle = try await library.contentForNoteEmbed(cards[0], from: source, source: raw, trail: [source.noteID, target.noteID])
        guard case .cycle = cycle else { preconditionFailure("Circular note embed resolved recursively") }
        let pdf = try await library.contentForNoteEmbed(cards[1], from: source, source: raw, trail: [source.noteID])
        guard case .pdf(_, let physical, let anchor, let bytes) = pdf else { preconditionFailure("No bound PDF page") }
        precondition(physical == 2 && anchor.book == book.generation && anchor.revision == revision.id.lowercased())
        precondition(anchor.pageID == pages[1] && bytes.prefix(4) == Data([0x89, 0x50, 0x4e, 0x47]))
        let reordered = PDFDocument(url: file)!
        let selected = reordered.page(at: 1)!
        reordered.removePage(at: 1)
        reordered.insert(selected, at: 0)
        let edited = root.appending(path: "Reordered Embedded Folio.pdf")
        precondition(reordered.write(to: edited))
        _ = try await library.savePDFRevision(from: edited, bookID: book.id, expectedParent: revision.id,
                                              pages: [pages[1], pages[0], pages[2]])
        let movedText = "Preface.\n\n" + raw
        let moved = try await library.savePersonalNote(noteID: source.noteID, revisionID: UUID(), baseID: source.id,
                                                       title: source.title, source: Data(movedText.utf8))
        let movedPDF = try await library.contentForNoteEmbed(ReaderNoteEmbed.matches(in: moved.source)[1], from: moved,
                                                            source: movedText, trail: [moved.noteID])
        guard case .pdf(_, 2, let retained, _) = movedPDF else { preconditionFailure("PDF embed retargeted after reorder") }
        precondition(retained == anchor)
        let historicalFile = try await library.file(for: revision)
        let archived = root.appending(path: "Archived Embedded Folio.pdf")
        try FileManager.default.moveItem(at: historicalFile, to: archived)
        let movedCard = ReaderNoteEmbed.matches(in: moved.source)[1]
        func movedEmbed() async throws -> ReaderNoteEmbedContent {
            try await library.contentForNoteEmbed(movedCard, from: moved, source: movedText, trail: [moved.noteID])
        }
        guard case .pdfNeedsDownload(let title, 2, let requested) = try await movedEmbed() else {
            preconditionFailure("The missing historical PDF page had no download action")
        }
        precondition(title == book.title && requested == anchor)
        do {
            try await library.downloadPDFForNoteEmbed(requested) { request in
                guard case .pdf(let historical) = request, historical == revision else {
                    preconditionFailure("The download was redirected to another PDF edition")
                }
                _ = try await library.installCloudRevision(edited, for: historical)
            }
            preconditionFailure("Download accepted bytes from the current revision")
        } catch ReaderFailure.invalidCloudData {}
        guard case .pdfNeedsDownload(_, 2, let retry) = try await movedEmbed(), retry == requested else {
            preconditionFailure("A failed download lost the original requested page")
        }
        try await library.downloadPDFForNoteEmbed(retry) { request in
            guard case .pdf(let historical) = request, historical == revision else {
                preconditionFailure("The retry requested a different PDF edition")
            }
            _ = try await library.installCloudRevision(archived, for: historical)
        }
        guard case .pdf(_, 2, let recovered, let thumbnail) = try await movedEmbed() else {
            preconditionFailure("The newly downloaded PDF page did not render")
        }
        precondition(recovered == requested && thumbnail == bytes)
        let originalFile = try await library.file(for: book)
        try FileManager.default.removeItem(at: originalFile)
        func originalEmbed() async throws -> ReaderNoteEmbedContent {
            try await library.contentForNoteEmbed(originalCard, from: originalNote, source: originalNote.markdown,
                                                  trail: [originalNote.noteID])
        }
        guard case .pdfNeedsDownload(_, 3, let original) = try await originalEmbed(), original.revision == nil else {
            preconditionFailure("The original was confused with a downloaded revision")
        }
        try await library.downloadPDFForNoteEmbed(original) { request in
            guard case .original(let source) = request, source.generation == book.generation else {
                preconditionFailure("An embed of the original requested a revision instead")
            }
            _ = try await library.installCloudFile(file, for: source)
        }
        guard case .pdf(_, 3, let reopenedOriginal, _) = try await originalEmbed() else {
            preconditionFailure("The downloaded original PDF page did not render")
        }
        precondition(reopenedOriginal == original && reopenedOriginal.pageID == pages[2])
        try await library.setRemoved(true, for: book.id)
        guard case .unavailable = try await movedEmbed() else { preconditionFailure("Deleted PDF remained embedded") }
        do {
            try await library.downloadPDFForNoteEmbed(requested) { _ in
                preconditionFailure("A deleted PDF was requested again")
            }
            preconditionFailure("A deleted PDF was eligible for download")
        } catch ReaderAINoteCitationError.editionUnavailable {}
        let protectedFile = root.appending(path: "Protected Embed.pdf")
        var box = CGRect(x: 0, y: 0, width: 240, height: 160)
        let protection = [kCGPDFContextOwnerPassword: "embeds-owner", kCGPDFContextAllowsCopying: false] as CFDictionary
        let protected = CGContext(consumer: CGDataConsumer(url: protectedFile as CFURL)!, mediaBox: &box, protection)!
        protected.beginPDFPage(nil)
        protected.fill(box)
        protected.endPDFPage()
        protected.closePDF()
        _ = try await library.importBook(from: protectedFile)
        let noCopy = try await note("Permission Host", "![[Protected Embed.pdf#page=1]]")
        let restricted = try await library.contentForNoteEmbed(ReaderNoteEmbed.matches(in: noCopy.source)[0], from: noCopy,
                                                              source: noCopy.markdown, trail: [noCopy.noteID])
        guard case .restricted = restricted else { preconditionFailure("A protected PDF generated an embedded page image") }
        precondition(noCopy.embedBindings == nil)
        print("Note embeds preserved Markdown, privacy and cycles, retrieved the exact historical PDF after a failed download, and honored deletion")
    }

    private static func checkNoteLinkPreviews(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Note Link Previews"))
        func note(_ title: String, _ text: String, secret: Bool = false) async throws -> ReaderNoteRevision {
            try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: title,
                                               source: Data(text.utf8), privateNote: secret)
        }
        let metadata = "---\r\npath: Research/Harbor.md\r\n---\r\n\r\n"
        let first = "## 靠岸 🐚\r\n同名标题的第一节。\r\n\r\n第一个段落。\r\n\r\n### 海风\r\n\r\n保留子标题。\r\n\r\n"
        let second = "## 靠岸 🐚\r\n同名标题的第二节。\r\n\r\n第二个段落。\r\n\r\n"
        let target = try await note("Harbor", metadata + first + second + "# 后记\r\n\r\n不应出现在章节预览。")
        let secret = try await note("Harbor", "## 靠岸 🐚\n\n私密内容", secret: true)
        let paragraph = target.blocks.first { String(decoding: target.source[$0.start..<$0.end], as: UTF8.self) == "第一个段落。\r\n" }!
        let raw = "[[Research/Harbor.md#靠岸 🐚]] then [[Harbor^\(paragraph.id.uuidString)]] then [[Harbor]]."
        let source = try await note("Preview Origin", raw)
        let shelf = try await library.personalNoteShelf()
        let sourceNote = shelf.notes.first { $0.id == source.noteID }!
        let links = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(raw))
        precondition(links.count == 3)
        func resolve(_ link: ReaderNoteWikiLink.Match, revision: ReaderNoteRevision, notes: [ReaderPersonalNote]) -> ReaderNoteWikiLink.Resolution {
            link.resolve(from: sourceNote, revision: revision, markdown: raw, notes: notes, notebooks: shelf.notebooks)!
        }
        let heading = resolve(links[0], revision: source, notes: shelf.notes)
        precondition(!heading.alreadyBound && heading.destinations.count == 2)
        let previews = ReaderNoteLinkPreview(resolution: heading, anchor: links[0].target.anchor, notes: shelf.notes, isPrivate: false)
        precondition(previews.targets.allSatisfy { $0.revision.noteID == target.noteID && $0.revision.noteID != secret.noteID })
        let sections = previews.targets.map { $0.excerpt().markdown }
        guard sections == [first, second] else { fatalError("Incorrect heading preview ranges: \(sections.debugDescription)") }
        let block = ReaderNoteLinkPreview(resolution: resolve(links[1], revision: source, notes: shelf.notes),
                                          anchor: links[1].target.anchor, notes: shelf.notes, isPrivate: false)
        precondition(block.targets.map { $0.excerpt().markdown.trimmingCharacters(in: .newlines) } == ["第一个段落。"])
        let whole = ReaderNoteLinkPreview(resolution: resolve(links[2], revision: source, notes: shelf.notes),
                                          anchor: nil, notes: shelf.notes, isPrivate: false)
        precondition(whole.targets.count == 1 && whole.targets[0].excerpt().markdown.hasPrefix("\r\n" + first))
        let afterPreview = try await library.personalNotes()
        precondition(afterPreview.first(where: { $0.id == source.noteID })?.current == source)

        let binding = ReaderNoteLinkBinding(source: heading.source, destination: heading.destinations[0], revision: target)!
        let bound = try await library.confirmPersonalNoteLink(binding, noteID: source.noteID, baseID: source.id, targetRevision: target.id)
        _ = try await library.savePersonalNote(noteID: target.noteID, revisionID: UUID(), baseID: target.id,
                                               title: "Renamed Harbor", source: Data((metadata + second + first).utf8))
        let reloaded = try await library.personalNotes()
        let retained = resolve(links[0], revision: bound, notes: reloaded)
        let moved = ReaderNoteLinkPreview(resolution: retained, anchor: links[0].target.anchor, notes: reloaded, isPrivate: false)
        precondition(retained.alreadyBound && moved.targets.count == 1)
        guard moved.targets[0].destination.title == "Renamed Harbor" && moved.targets[0].excerpt().markdown == first else {
            fatalError("A saved link no longer previews its original heading after moving it")
        }
        try await library.trashPersonalNote(target.noteID)
        let final = try await library.personalNotes()
        let unavailable = resolve(links[0], revision: bound, notes: final)
        precondition(unavailable.alreadyBound && unavailable.destinations.isEmpty)

        let long = try await note("Long Preview", String(repeating: "🇨🇳", count: 2_401))
        let destination = ReaderNoteWikiLink.Destination(id: .init(revision: long.id, sourceBytes: nil),
                                                        noteID: long.noteID, title: long.title, notebook: "Default", line: nil)
        let excerpt = ReaderNoteLinkPreview.Target(destination: destination, revision: long, anchor: nil).excerpt()
        precondition(excerpt.truncated && excerpt.markdown.count == 2_400)
        print("Note link previews preserved duplicated headings, paragraph bytes and privacy without binding a previewed link")
    }

    private static func checkNoteGraph(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Note Graph"))
        let field = try await library.createNotebook("Field Work")
        let tag = try await library.createNoteTag("Estuary")
        func note(_ title: String, _ text: String, notebook: UUID? = nil, secret: Bool = false) async throws -> ReaderNoteRevision {
            try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: title,
                                               source: Data(text.utf8), privateNote: secret, notebookID: notebook)
        }
        let beta = try await note("Beta", "---\npath: \"Research/Estuary/Beta.md\"\n---\n\n# Arrival", notebook: field.id)
        let alpha = try await note("Alpha", "[[Research/Estuary/Beta.md#Arrival]] and [[Beta]].")
        let gamma = try await note("Gamma", "[[Alpha]]")
        let delta = try await note("Delta", "[[Gamma]]")
        let isolated = try await note("Isolated", "We mentioned Beta once.")
        let privateTarget = try await note("Beta", "Private entry", secret: true)
        let privateSource = try await note("Private Alpha", "[[Beta]] and [[Alpha]]", secret: true)
        let ambiguous = try await note("Ambiguous", "[[Dock]]")
        let firstDock = try await note("Dock", "North")
        let secondDock = try await note("Dock", "South")
        let unsafePath = try await note("Invalid Path", "---\npath: ../NotOwned.md\n---\n\nOpen water.")
        try await library.setNoteTag(tag.id, on: beta.noteID, attached: true)
        try await library.setNoteTag(tag.id, on: gamma.noteID, attached: true)
        let initial = try await library.personalNoteGraph(isPrivate: false)
        let initialIDs = Set(initial.nodes.map(\.id))
        precondition(initialIDs == Set([beta, alpha, gamma, delta, isolated, ambiguous, firstDock, secondDock, unsafePath].map(\.noteID)))
        precondition(initial.edges == [.init(source: alpha.noteID, target: beta.noteID),
                                       .init(source: gamma.noteID, target: alpha.noteID),
                                       .init(source: delta.noteID, target: gamma.noteID)])
        let privateGraph = try await library.personalNoteGraph(isPrivate: true)
        precondition(Set(privateGraph.nodes.map(\.id)) == [privateTarget.noteID, privateSource.noteID])
        precondition(privateGraph.edges == [.init(source: privateSource.noteID, target: privateTarget.noteID)])
        precondition(privateGraph.nodes.allSatisfy { $0.path == nil })
        do {
            _ = try await library.personalNoteGraph(isPrivate: false, focus: privateTarget.noteID)
            preconditionFailure("A private note became the center of the public graph")
        } catch ReaderNoteError.unavailable {}

        let local = try await library.personalNoteGraph(isPrivate: false, focus: alpha.noteID)
        let direct = local.projected(depth: 1, filters: .init())
        precondition(Set(direct.nodes.map(\.id)) == [alpha.noteID, beta.noteID, gamma.noteID])
        let extended = local.projected(depth: 2, filters: .init())
        precondition(Set(extended.nodes.map(\.id)) == [alpha.noteID, beta.noteID, gamma.noteID, delta.noteID])
        let filtered = local.projected(depth: 2, filters: .init(tag: tag.id.uuidString, notebook: field.id.uuidString,
                                                              folder: "folder:Research/Estuary", path: "beta.md"))
        precondition(Set(filtered.nodes.map(\.id)) == [alpha.noteID, beta.noteID])
        let destination = filtered.nodes.first(where: { $0.id == beta.noteID })!
        precondition(destination.path == "Research/Estuary/Beta.md")
        precondition(destination.group(by: .folder, activeTag: nil)?.title == "Research/Estuary")
        precondition(destination.group(by: .tag, activeTag: nil)?.id == tag.id.uuidString)
        precondition(destination.group(by: .notebook, activeTag: nil)?.title == field.name)
        precondition(destination.group(by: .path, activeTag: nil)?.title == destination.path)
        precondition(initial.nodes.first { $0.id == unsafePath.noteID }?.path == unsafePath.noteID.uuidString + ".md")
        let layout = try ReaderNoteGraphLayout(extended.topology)
        let duplicateLayout = try ReaderNoteGraphLayout(extended.topology)
        precondition(layout == duplicateLayout && layout.locations[alpha.noteID] == .zero)
        let expandedBounds = layout.bounds.insetBy(dx: -0.01, dy: -0.01)
        precondition(layout.locations.count == extended.nodes.count && layout.locations.values.allSatisfy {
            $0.x.isFinite && $0.y.isFinite && expandedBounds.contains($0)
        })
        let crowded = ReaderNoteGraph.Topology(ids: (0..<620).map { _ in UUID() }, edges: [], focus: nil)
        let crowdedLayout = try ReaderNoteGraphLayout(crowded)
        precondition(crowdedLayout.locations.count == 620 && crowdedLayout.bounds.width > 0)

        let incoming = try await library.personalNoteLinks(for: beta.noteID)
        let mention = incoming.mentions.first { $0.passage.noteID == isolated.noteID }!
        _ = try await library.linkPersonalNoteMention(mention.passage, to: mention.candidates[0])
        let converted = try await library.personalNoteGraph(isPrivate: false)
        precondition(converted.edges == initial.edges.union([.init(source: isolated.noteID, target: beta.noteID)]))
        _ = try await library.savePersonalNote(noteID: beta.noteID, revisionID: UUID(), baseID: beta.id,
                                               title: "Moved Beta", source: Data("---\npath: Archive/Beta.md\n---\n\n# Arrival".utf8))
        let changed = try await library.personalNoteGraph(isPrivate: false)
        precondition(changed.edges.contains(.init(source: isolated.noteID, target: beta.noteID)))
        precondition(changed.nodes.first { $0.id == beta.noteID }?.folder == "Archive")
        try await library.trashPersonalNote(gamma.noteID)
        let trashed = try await library.personalNoteGraph(isPrivate: false)
        precondition(!trashed.nodes.contains { $0.id == gamma.noteID }
                     && !trashed.edges.contains { $0.source == gamma.noteID || $0.target == gamma.noteID })
        print("Note graph preserved isolates and stable links, separated private notes, and filtered local relationships by depth, folder, tag and path")
    }

    private static func checkNoteLinks(in root: URL) async throws {
        let path = root.appending(path: "Note Link Index")
        let library = ReaderLibrary(root: path)
        let dock = try await library.createNotebook("Dock")
        let target = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Harbor",
                                                        source: Data("---\r\naliases: [港口, \"North Wharf\"]\r\n---\r\n\r\n# Arrivals".utf8),
                                                        notebookID: dock.id)
        let other = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Harbor",
                                                       source: Data("# Arrivals".utf8))
        let raw = """
        ---\r
        title: Harbor\r
        ---\r
        \r
        🐚 Harbor and 港口船期 and **North Wharf**. Harbors and **Harbor**s are different words.\r
        \r
        Use [[Dock/Harbor#Arrivals]], [[Unknown]], and [[Harbor]].\r
        \r
        Code `Harbor`, formula $Harbor$, [Harbor](https://example.org), or ![[Harbor]].\r
        \r
        ```text\r
        Harbor 港口\r
        ```\r
        """
        let source = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Passage",
                                                        source: Data(raw.utf8))
        let secretSource = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Hidden Passage",
                                                              source: Data("Harbor and [[Dock/Harbor#Arrivals]]".utf8), privateNote: true)
        let initial = try await library.personalNoteLinks(for: source.noteID)
        precondition(initial.outgoing.count == 3)
        precondition(initial.outgoing[0].destinations.map(\.noteID) == [target.noteID])
        precondition(initial.outgoing[1].destinations.isEmpty)
        precondition(Set(initial.outgoing[2].destinations.map(\.noteID)) == [target.noteID, other.noteID])
        let incoming = try await library.personalNoteLinks(for: target.noteID)
        precondition(incoming.backlinks.map(\.noteID) == [source.noteID])
        precondition(incoming.mentions.map(\.passage.label) == ["Harbor", "港口", "North Wharf"],
                     "Unexpected suggestions: \(incoming.mentions.map(\.passage.label))")
        let ambiguous = incoming.mentions[0]
        precondition(Set(ambiguous.candidates.map(\.noteID)) == [target.noteID, other.noteID])
        for mention in incoming.mentions {
            precondition(String(decoding: source.source[mention.id.range], as: UTF8.self) == mention.passage.label)
            precondition(mention.passage.context.hasPrefix("🐚 Harbor"))
        }
        let hidden = try await library.personalNoteLinks(for: secretSource.noteID)
        precondition(hidden.outgoing.first?.destinations.isEmpty == true)
        let reopened = ReaderLibrary(root: path)
        let reloaded = try await reopened.personalNoteLinks(for: target.noteID)
        precondition(reloaded.mentions == incoming.mentions)
        let destination = ambiguous.candidates.first(where: { $0.noteID == target.noteID })!
        let updated = try await library.linkPersonalNoteMention(ambiguous.passage, to: destination)
        precondition(updated.source == Data(raw.replacingOccurrences(of: "🐚 Harbor", with: "🐚 [[Dock/Harbor]]").utf8))
        precondition(updated.wikiLinkBindings?.map(\.targetNoteID) == [target.noteID])
        let converted = try await library.personalNoteLinks(for: target.noteID)
        precondition(converted.backlinks.count == 2 && converted.mentions.map(\.passage.label) == ["港口", "North Wharf"])
        do {
            _ = try await library.linkPersonalNoteMention(ambiguous.passage, to: destination)
            preconditionFailure("An old result may not convert another occurrence")
        } catch ReaderNoteError.versionsChanged {}
        _ = try await library.savePersonalNote(noteID: target.noteID, revisionID: UUID(), baseID: target.id,
                                               title: "Renamed Harbor", source: target.source)
        let renamed = try await library.personalNoteLinks(for: target.noteID)
        precondition(renamed.backlinks.count == 1 && renamed.backlinks[0].label == "[[Dock/Harbor]]")
        try await library.trashPersonalNote(source.noteID)
        try await library.retirePersonalNote(source.noteID)
        let retired = try await library.personalNoteLinks(for: target.noteID)
        precondition(retired.backlinks.isEmpty && retired.mentions.isEmpty)
        print("Note links indexed exact occurrences, excluded literal and private text, and converted a selected homonym atomically")
    }

    private static func checkWikiLinkCompletion(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Link Completion"))
        let sailing = try await library.createNotebook("航海")
        let dock = try await library.createNotebook("码头")
        let createID = UUID()
        let target = try await library.savePersonalNote(noteID: createID, revisionID: UUID(), baseID: nil, title: "港口",
                                                         source: Data("---\r\naliases: [外港, \"North, Dock\"]\r\n---\r\n\r\n# 到港\r\n\r\n正文 🐚\r\n\r\n~~~\r\n样例代码\r\n~~~".utf8), notebookID: sailing.id)
        _ = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "港口",
                                               source: Data("---\naliases:\n  - 内港\n  - 'Dock A'\n---\n\n# 到港".utf8), notebookID: dock.id)
        let secret = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "私密港口",
                                                         source: Data("---\naliases: 秘密港\n---".utf8), privateNote: true)
        let draft = "前文 [[外港#到 后文"
        let caret = ("前文 [[外港#到" as NSString).length
        let origin = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "航海记录",
                                                         source: Data(draft.utf8))
        let snapshot = try await library.personalNoteShelf()
        func complete(_ query: String, source: ReaderNoteRevision = origin) -> [ReaderNoteLinkCompletion.Choice] {
            let position = NSRange(location: query.utf16.count, length: 0)
            return ReaderNoteLinkCompletion(in: query, selection: [position])?
                .choices(origin: source, notes: snapshot.notes, notebooks: snapshot.notebooks) ?? []
        }
        precondition(target.linkAliases == ["外港", "North, Dock"])
        precondition(complete("[[North, D").map(\.destination.noteID) == [target.noteID])
        precondition(complete("[[内港").map(\.destination.notebook) == [dock.name])
        precondition(Set(complete("[[港口").map(\.destination.notebook)) == [sailing.name, dock.name])
        precondition(complete("[[秘密").isEmpty && complete("[[秘密", source: secret).map(\.destination.noteID) == [secret.noteID])
        let blocks = complete("[[外港^正文")
        precondition(blocks.count == 1 && blocks[0].reference.contains("^"))
        precondition(complete("[[外港^样例代码").isEmpty)

        for literal in [#"\[[外港"#, "![[外港", "`[[外港`", "$[[外港$", "~~~\n[[外港\n~~~"] {
            let position = NSMaxRange((literal as NSString).range(of: "[[外港"))
            precondition(ReaderNoteLinkCompletion(in: literal, selection: [NSRange(location: position, length: 0)]) == nil)
        }
        let currentLink = "[[旧目标]] 后面的内容"
        let replacement = ReaderNoteLinkCompletion(in: currentLink, selection: [NSRange(location: 3, length: 0)])!
        precondition((currentLink as NSString).substring(with: replacement.range) == "[[旧目标]]")
        let completion = ReaderNoteLinkCompletion(in: draft, selection: [NSRange(location: caret, length: 0)])!
        let heading = completion.choices(origin: origin, notes: snapshot.notes, notebooks: snapshot.notebooks).first!
        precondition(heading.destination.noteID == target.noteID && heading.reference == "[[航海/港口#到港]]")
        let proposed = (draft as NSString).replacingCharacters(in: completion.range, with: heading.reference)
        precondition(proposed == "前文 [[航海/港口#到港]] 后文")
        let inserted = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(proposed)).first!
        let binding = ReaderNoteLinkBinding(source: inserted.sourceBytes(in: proposed)!, destination: heading.destination, revision: target)!
        let result = try await library.confirmPersonalNoteLink(binding, noteID: origin.noteID, baseID: origin.id,
                                                               targetRevision: target.id, replacementSource: Data(proposed.utf8))
        precondition(result.markdown == proposed && result.wikiLinkBindings == [binding])
        let aliases = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument("[[外港]]"))[0].target
        precondition(aliases.destinations(from: .init(id: origin.noteID, versions: [origin]), notes: snapshot.notes,
                                         notebooks: snapshot.notebooks).map(\.noteID) == [target.noteID])

        let undone = try await library.restorePersonalNoteLinkEdit(noteID: origin.noteID, baseID: result.id, snapshotID: origin.id)
        precondition(undone.source == origin.source && undone.wikiLinkBindings == nil)
        _ = try await library.savePersonalNote(noteID: target.noteID, revisionID: UUID(), baseID: target.id,
                                               title: "改名港口", source: target.source)
        let redone = try await library.restorePersonalNoteLinkEdit(noteID: origin.noteID, baseID: undone.id, snapshotID: result.id)
        precondition(redone.markdown == proposed && redone.wikiLinkBindings == [binding])
        let after = try await library.personalNoteShelf()
        precondition(binding.destination(from: redone, notes: after.notes, notebooks: after.notebooks)?.title == "改名港口")
        print("Wiki completion used titles, aliases, paths, headings and stable blocks, and restored the binding on redo after a rename")
    }

    private static func checkStableNoteLinks(in root: URL) async throws {
        let mac = ReaderLibrary(root: root.appending(path: "Stable Links Mac"))
        let pad = ReaderLibrary(root: root.appending(path: "Stable Links iPad"))
        let restored = ReaderLibrary(root: root.appending(path: "Stable Links Restore"))
        let shelf = try await mac.createNotebook("Dock")
        let movedShelf = try await mac.createNotebook("Archive")
        let heading = "# Arrival 🐚"
        let target = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Harbor",
                                                    source: Data("Before.\r\n\r\n\(heading)".utf8), notebookID: shelf.id)
        let impostor = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Harbor",
                                                      source: Data(heading.utf8))
        let literal = "[[Harbor#Arrival 🐚]]"
        let first = "Bind \(literal)."
        let second = "Leave \(literal) unbound."
        let origin = try await mac.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil, title: "Links",
                                                    source: Data("\(first)\r\n\r\n\(second)".utf8))
        let before = try await mac.personalNoteShelf()
        let match = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(origin.markdown))[0]
        let originNote = before.notes.first { $0.id == origin.noteID }!
        let destinations = match.target.destinations(from: originNote, notes: before.notes, notebooks: before.notebooks)
        precondition(Set(destinations.map(\.noteID)) == [target.noteID, impostor.noteID])
        let destination = destinations.first { $0.noteID == target.noteID }!
        let binding = ReaderNoteLinkBinding(source: match.sourceBytes(in: origin.markdown)!, destination: destination,
                                            revision: target)!
        let saved = try await mac.confirmPersonalNoteLink(binding, noteID: origin.noteID, baseID: origin.id,
                                                          targetRevision: target.id)
        let retry = try await mac.confirmPersonalNoteLink(binding, noteID: origin.noteID, baseID: saved.id,
                                                          targetRevision: target.id)
        precondition(saved == retry && saved.source == origin.source && saved.wikiLinkBindings == [binding])
        let oldTargetBlock = target.blocks.last!.id
        precondition(binding.targetBlock?.id == oldTargetBlock)
        let renamed = try await mac.savePersonalNote(noteID: target.noteID, revisionID: UUID(), baseID: target.id,
                                                     title: "North Wharf", source: Data("\(heading)\r\n\r\nBefore.".utf8))
        try await mac.moveNote(target.noteID, to: movedShelf.id)
        precondition(renamed.blocks.first?.id == oldTargetBlock)
        let reordered = try await mac.savePersonalNote(noteID: origin.noteID, revisionID: UUID(), baseID: saved.id,
                                                       title: saved.title, source: Data("\(second)\r\n\r\n\(first)".utf8))
        let reorderedMatches = ReaderNoteWikiLink.matches(in: ReaderMarkdownDocument(reordered.markdown))
        let unboundBytes = reorderedMatches[0].sourceBytes(in: reordered.markdown)!
        let boundBytes = reorderedMatches[1].sourceBytes(in: reordered.markdown)!
        precondition(reordered.linkBinding(at: unboundBytes, in: reordered.source) == nil)
        let movedBinding = reordered.linkBinding(at: boundBytes, in: reordered.source)!
        precondition(movedBinding.targetNoteID == target.noteID && movedBinding.targetBlock?.id == oldTargetBlock)

        func assertTarget(on library: ReaderLibrary) async throws {
            let nearby = try await library.personalNoteShelf()
            let current = nearby.notes.first { $0.id == origin.noteID }!.current
            let bound = current.wikiLinkBindings!.first!
            let found = bound.destination(from: current, notes: nearby.notes, notebooks: nearby.notebooks)!
            precondition(current.source == reordered.source && bound.noteBytes == boundBytes)
            precondition(found.noteID == target.noteID && found.title == "North Wharf")
            precondition(found.id.revision == renamed.id)
            precondition(found.id.sourceBytes.map { String(decoding: renamed.source[$0], as: UTF8.self) } == "Arrival 🐚")
        }
        try await assertTarget(on: mac)
        let records = try await mac.pendingCloudChanges(limit: 100).reversed().map {
            ReaderRemoteRecord(change: $0, systemFields: Data([1]))
        }
        _ = try await pad.applyCloudCatalogPage(records, account: "wiki-bindings", checkpoint: Data([1]))
        try await assertTarget(on: pad)
        let packed = try await ReaderBackupArchive.create(from: mac.freezeBackup())
        let restore = try await restored.previewRestore(ReaderBackupArchive.read(packed.url))
        try await restored.restoreBackup(restore, replaceConflicts: false)
        try await assertTarget(on: restored)

        let answer = ReaderAINoteDraft(answer: ReaderAIAnswer(formalMarkdown: "Saved answer.", question: "Question")!, source: nil)
        let left = try await mac.appendAIAnswer(answer, to: origin.noteID, baseID: reordered.id, operation: UUID()).revision
        let right = try await pad.appendAIAnswer(answer, to: origin.noteID, baseID: reordered.id, operation: UUID()).revision
        let incoming = try remote(right, kind: .noteRevision, id: right.id.uuidString, version: right.id.uuidString)
        _ = try await mac.applyCloudCatalogPage([incoming], account: "wiki-bindings", checkpoint: Data([2]))
        let merged = try await mac.personalNotes().first { $0.id == origin.noteID }!.current
        precondition(merged.wikiLinkBindings == [movedBinding] && Set(merged.parents) == [left.id, right.id])
        let modernBytes = try JSONEncoder().encode(merged)
        var object = try JSONSerialization.jsonObject(with: modernBytes) as! [String: Any]
        object.removeValue(forKey: "wikiLinkBindings")
        let legacyBytes = try JSONSerialization.data(withJSONObject: object)
        for (earlier, later) in [(modernBytes, legacyBytes), (legacyBytes, modernBytes)] {
            let combined = try ReaderCloudMerge.coalescingNoteRevisions(earlier, later)!
            let decoded = try JSONDecoder().decode(ReaderNoteRevision.self, from: combined)
            precondition(decoded == merged)
        }

        try await mac.trashPersonalNote(target.noteID)
        let active = try await mac.personalNoteShelf()
        precondition(active.notes.contains { $0.id == impostor.noteID })
        precondition(movedBinding.destination(from: merged, notes: active.notes, notebooks: active.notebooks) == nil)
        let alternatives = reorderedMatches[1].target.destinations(from: origin.noteID, isPrivate: false,
                                                                   notes: active.notes, notebooks: active.notebooks)
        precondition(alternatives.map(\.noteID) == [impostor.noteID])
        let replacement = ReaderNoteLinkBinding(source: boundBytes, destination: alternatives[0], revision: impostor)!
        do {
            _ = try await mac.confirmPersonalNoteLink(replacement, noteID: origin.noteID, baseID: merged.id,
                                                      targetRevision: impostor.id)
            preconditionFailure("Opening a broken link must not reassign it automatically")
        } catch ReaderNoteError.versionsChanged {}
        try await mac.restoreTrashedPersonalNote(target.noteID)
        do {
            _ = try await mac.confirmPersonalNoteLink(replacement, noteID: origin.noteID, baseID: merged.id,
                                                      targetRevision: impostor.id, replacingUnavailable: movedBinding)
            preconditionFailure("The old destination became available before confirmation")
        } catch ReaderNoteError.versionsChanged {}
        try await mac.trashPersonalNote(target.noteID)
        let repaired = try await mac.confirmPersonalNoteLink(replacement, noteID: origin.noteID, baseID: merged.id,
                                                             targetRevision: impostor.id, replacingUnavailable: movedBinding)
        precondition(repaired.source == merged.source && repaired.wikiLinkBindings == [replacement])
        precondition(repaired.linkBinding(at: unboundBytes, in: repaired.source) == nil)
        precondition(replacement.destination(from: repaired, notes: active.notes, notebooks: active.notebooks)?.noteID == impostor.noteID)
        do {
            _ = try await mac.confirmPersonalNoteLink(replacement, noteID: origin.noteID, baseID: merged.id,
                                                      targetRevision: impostor.id, replacingUnavailable: movedBinding)
            preconditionFailure("A stale repair request cannot branch the source revision")
        } catch ReaderNoteError.versionsChanged {}
        let undone = try await mac.restorePersonalNoteLinkEdit(noteID: origin.noteID, baseID: repaired.id, snapshotID: merged.id)
        precondition(undone.source == merged.source && undone.wikiLinkBindings == [movedBinding])
        let redone = try await mac.restorePersonalNoteLinkEdit(noteID: origin.noteID, baseID: undone.id, snapshotID: repaired.id)
        precondition(redone.source == merged.source && redone.wikiLinkBindings == [replacement])
        let rewritten = try ReaderNoteRevision(noteID: origin.noteID, parents: [reordered], title: reordered.title,
                                                source: Data("\(second)\r\n\r\n`\(literal)`".utf8))
        precondition(rewritten.wikiLinkBindings == nil)
        print("Confirmed wiki links retained occurrence and target identity through rename, moves, CloudKit replay, backup, and older merge snapshots")
        print("A broken note link required an explicit repair, rejected a restored target or stale request, and preserved Markdown through undo and redo")
    }

    private static func checkConcurrentNoteAppends(in root: URL) async throws {
        let mac = ReaderLibrary(root: root.appending(path: "Append Mac"))
        let pad = ReaderLibrary(root: root.appending(path: "Append iPad"))
        let third = ReaderLibrary(root: root.appending(path: "Append Third"))
        let edited = ReaderLibrary(root: root.appending(path: "Append Edited"))
        let noteID = UUID()
        let base = try await mac.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: nil, title: "Append",
                                                  source: Data("共同基础 👩‍💻\r\n".utf8))
        let a = UUID(uuidString: "00000000-0000-4000-8000-000000000030")!
        let b = UUID(uuidString: "00000000-0000-4000-8000-000000000010")!
        let c = UUID(uuidString: "00000000-0000-4000-8000-000000000020")!
        let d = UUID(uuidString: "00000000-0000-4000-8000-000000000005")!

        func draft(_ question: String, fingerprint character: String) -> ReaderAINoteDraft {
            let fingerprint = String(repeating: character, count: 64)
            let quote = "Café carries the record."
            let answer = ReaderAIAnswer(formalMarkdown: "“\(quote)” [[S1]]  \r\n", question: question)!
            let target = ReaderAICitationTarget(label: question, anchor: .pdf(fingerprint: fingerprint, pages: [
                .init(pageID: ReaderPDFAnchor.originalPages(count: 1)[0], ranges: [0..<quote.utf16.count]),
            ]), text: quote)
            let review = ReaderAICitationReview(document: answer.document, passage: .init(text: quote, citation: target))
            return .init(answer: answer, source: .book(.init(bookID: fingerprint, number: 0), revision: nil), review: review)
        }

        func current(_ library: ReaderLibrary) async throws -> ReaderNoteRevision {
            let note = try await library.personalNotes().first!
            precondition(note.versions.count == 1)
            return note.current
        }

        func deliver(_ revisions: [ReaderNoteRevision], to library: ReaderLibrary, cursor: UInt8) async throws {
            let records = try revisions.map { try remote($0, kind: .noteRevision, id: $0.id.uuidString, version: $0.id.uuidString) }
            _ = try await library.applyCloudCatalogPage(records, account: "append", checkpoint: Data([cursor]))
        }

        let da = draft("甲", fingerprint: "a")
        let db = draft("乙", fingerprint: "b")
        let dc = draft("丙", fingerprint: "c")
        let dd = draft("丁", fingerprint: "d")
        for peer in [pad, third, edited] { try await deliver([base], to: peer, cursor: 1) }
        let ra = try await mac.appendAIAnswer(da, to: noteID, baseID: base.id, operation: a).revision
        let rb = try await mac.appendAIAnswer(db, to: noteID, baseID: ra.id, operation: b).revision
        let rc = try await pad.appendAIAnswer(dc, to: noteID, baseID: base.id, operation: c).revision
        try await deliver([rb], to: pad, cursor: 2)
        let whileWaiting = try await current(pad)
        precondition(whileWaiting == rc)
        try await deliver([rc], to: mac, cursor: 2)
        try await deliver([ra, rc, rb], to: pad, cursor: 3)
        let first = try await current(mac)
        let other = try await current(pad)
        var expected = try dc.answer.appending(to: base.markdown).markdown
        expected = try da.answer.appending(to: expected).markdown
        expected = try db.answer.appending(to: expected).markdown
        precondition(first == other && first.source == Data(expected.utf8))
        precondition(first.parents == [b, c] && first.aiAnswerBlocks?.map(\.operation) == [c, a, b])

        try await deliver([ra, rc], to: third, cursor: 2)
        let partial = try await current(third)
        let rd = try await third.appendAIAnswer(dd, to: noteID, baseID: partial.id, operation: d).revision
        // The operation carries its observed frontier, so its historical parent can be rebuilt.
        try await deliver([rd], to: mac, cursor: 3)
        try await deliver([partial, rd, first], to: pad, cursor: 4)
        try await deliver([first, rb], to: third, cursor: 3)
        let final = try await current(mac)
        let finalPad = try await current(pad)
        let finalThird = try await current(third)
        precondition(final == finalPad && final == finalThird && final.parents == [d, b])
        let orderedDrafts = [dc, da, dd, db]
        expected = base.markdown
        for draft in orderedDrafts { expected = try draft.answer.appending(to: expected).markdown }
        precondition(final.source == Data(expected.utf8) && final.sourceDigest == Data(SHA256.hash(data: Data(expected.utf8))))
        let blocks = final.aiAnswerBlocks!
        let originalBlocks = [rc, ra, rd, rb].map { $0.aiAnswerBlocks!.last! }
        precondition(blocks.map(\.operation) == [c, a, d, b])
        for (index, block) in blocks.enumerated() {
            precondition(block.references == originalBlocks[index].references && block.references.count == 1)
            precondition(final.source[block.noteBytes].elementsEqual(orderedDrafts[index].answer.source))
        }
        let snapshot = try await mac.freezeBackup()
        precondition(snapshot.catalog.records.contains { $0.kind == .noteRevision && $0.id == final.id.uuidString })
        precondition(snapshot.catalog.records.contains { $0.kind == .noteRevision && $0.id == partial.id.uuidString })

        let edit = try await edited.savePersonalNote(noteID: noteID, revisionID: UUID(), baseID: base.id, title: base.title,
                                                     source: Data("手动修改\n".utf8))
        try await deliver([rb, rc, ra], to: edited, cursor: 2)
        let conflict = try await edited.personalNotes().first!
        precondition(Set(conflict.versions.map(\.id)) == [edit.id, b, c])

        do {
            _ = try await mac.appendAIAnswer(draft("改写同一操作", fingerprint: "e"), to: noteID, baseID: final.id, operation: a)
            preconditionFailure("Conflicting operation receipt was accepted")
        } catch ReaderFailure.invalidCloudData {}
        let altered = draft("甲", fingerprint: "e").block(operation: a, noteBytes: ra.aiAnswerBlocks!.last!.noteBytes)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ra)) as! [String: Any]
        fields["aiAnswerBlocks"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([altered]))
        let changed = try JSONDecoder().decode(ReaderNoteRevision.self, from: JSONSerialization.data(withJSONObject: fields))
        do {
            try await deliver([changed], to: mac, cursor: 4)
            preconditionFailure("Cloud replay replaced the source of a saved operation")
        } catch ReaderNoteError.operationConflict(let id) {
            precondition(id == a.uuidString)
        }
        let unchangedCursor = try await mac.cloudCheckpoint("append")
        precondition(unchangedCursor == Data([3]))
        try await deliver([ra, rd], to: mac, cursor: 4)
        let afterReplay = try await current(mac)
        precondition(afterReplay == final)
        let replayedSnapshot = try await mac.freezeBackup()
        precondition(replayedSnapshot.catalog.records.filter { $0.kind == .noteRevision }.count ==
                     snapshot.catalog.records.filter { $0.kind == .noteRevision }.count)

        let westRoot = root.appending(path: "Append Six Mac")
        let west = ReaderLibrary(root: westRoot)
        let east = ReaderLibrary(root: root.appending(path: "Append Six iPad"))
        let ids = (1...6).reversed().map { UUID(uuidString: "00000000-0000-4000-9000-00000000000\($0)")! }
        let drafts = [da, db, dc, dd, draft("戊", fingerprint: "e"), draft("己", fingerprint: "f")]
        for peer in [west, east] { try await deliver([base], to: peer, cursor: 1) }
        let one = try await west.appendAIAnswer(drafts[0], to: noteID, baseID: base.id, operation: ids[0]).revision
        let two = try await west.appendAIAnswer(drafts[1], to: noteID, baseID: one.id, operation: ids[1]).revision
        let three = try await east.appendAIAnswer(drafts[2], to: noteID, baseID: base.id, operation: ids[2]).revision
        let four = try await east.appendAIAnswer(drafts[3], to: noteID, baseID: three.id, operation: ids[3]).revision
        try await deliver([three], to: west, cursor: 2)
        try await deliver([one], to: east, cursor: 2)
        let westPartial = try await current(west)
        let eastPartial = try await current(east)
        let five = try await west.appendAIAnswer(drafts[4], to: noteID, baseID: westPartial.id, operation: ids[4]).revision
        let six = try await east.appendAIAnswer(drafts[5], to: noteID, baseID: eastPartial.id, operation: ids[5]).revision
        try await deliver([six], to: west, cursor: 3)
        try await deliver([five], to: east, cursor: 3)
        let reopened = ReaderLibrary(root: westRoot)
        let westWaiting = try await current(reopened)
        let eastWaiting = try await current(east)
        precondition(westWaiting == five && eastWaiting == six)
        try await deliver([four, six, one], to: reopened, cursor: 4)
        try await deliver([two, five], to: east, cursor: 4)
        let westFinal = try await current(reopened)
        let eastFinal = try await current(east)
        let order = [2, 3, 0, 5, 1, 4]
        let authors = [one, two, three, four, five, six]
        expected = base.markdown
        for index in order { expected = try drafts[index].answer.appending(to: expected).markdown }
        precondition(westFinal == eastFinal && westFinal.parents == [six.id, five.id] && westFinal.source == Data(expected.utf8))
        precondition(westFinal.aiAnswerBlocks?.map(\.operation) == order.map { ids[$0] })
        precondition(westFinal.aiAnswerBlocks?.map(\.references) == order.map { authors[$0].aiAnswerBlocks!.last!.references })
        print("Reader note appends converged across receipt batches, preserved citation identities, and kept ordinary edit conflicts")
    }

    private static func checkCloudCatalogCheckpoints(in directory: URL) async throws {
        let root = directory.appending(path: "Independent Cloud Checkpoints")
        let library = ReaderLibrary(root: root)
        let collection = ReaderCollection(name: "First catalog page")
        let record = try remote(collection, kind: .collection, id: collection.id, version: "first")
        let engine = "owner"
        let catalog = "owner:catalog"

        try await library.stageCloudChanges([record])
        try await library.saveCloudEngineCheckpoint(engine, to: Data([1]))
        let staged = try await library.snapshot()
        precondition(staged.collections.isEmpty)
        try await library.resetCloudCheckpoint(engine, discardInbox: false)

        let reopened = ReaderLibrary(root: root)
        let applied = try await reopened.applyCloudCatalogPage([record], account: catalog, checkpoint: Data([2]))
        let first = try await reopened.snapshot()
        precondition(applied && first.collections == [collection])
        try await reopened.saveCloudEngineCheckpoint(engine, to: Data([3]))
        var renamed = collection
        renamed.name = "Second catalog page"
        let update = try remote(renamed, kind: .collection, id: renamed.id, version: "second")
        _ = try await reopened.applyCloudCatalogPage([update], account: catalog, checkpoint: Data([4]))

        let last = try await reopened.snapshot()
        let engineState = try await reopened.cloudCheckpoint(engine)
        let catalogState = try await reopened.cloudCheckpoint(catalog)
        precondition(last.collections == [renamed] && engineState == Data([3]) && catalogState == Data([4]))

        let pending = try await reopened.addCollection(name: "Pending during cursor recovery")
        let undecodableEngine = try await reopened.cloudEngineState(engine)
        let undecodableCursor = try await reopened.cloudCatalogCursor(catalog)
        let outbox = try await reopened.pendingCloudChanges()
        precondition(undecodableEngine == nil && undecodableCursor == nil)
        precondition(outbox.contains { $0.kind == .collection && $0.id == pending.id })
    }

    private static func catalogCrashPage(collectionID: String, version: String) throws -> [ReaderRemoteRecord] {
        let uploaded = ReaderCollection(id: collectionID, name: "Uploaded before receipt")
        let peer = ReaderCollection(id: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", name: "Peer collection")
        return [try remote(uploaded, kind: .collection, id: uploaded.id, version: version),
                try remote(peer, kind: .collection, id: peer.id, version: "peer-version")]
    }

    private static func terminateCatalogProcess() -> Never {
        Darwin.raise(SIGKILL)
        preconditionFailure("Could not interrupt the fixture process")
    }

    private static func prepareCatalogCrash(at root: URL) async throws -> (ReaderPendingChange, ReaderPendingChange) {
        let library = ReaderLibrary(root: root)
        _ = try await library.advanceCloudCheckpoint(catalogCrashAccount, to: Data([1]))
        let collection = try await library.addCollection(name: "Uploaded before receipt")
        let file = root.appending(path: "Library.sqlite")
        // Force a version ordering in which ordinary concurrent merge would prefer the older upload.
        try runTestSQL("UPDATE reader_outbox SET version = 'FFFFFFFF-FFFF-4FFF-8FFF-FFFFFFFFFFFF'", at: file)
        let sent = try await library.pendingCloudChanges().first!
        let upload = try await library.prepareCloudUpload(for: sent)
        precondition(upload != nil)
        try await library.renameCollection(collection, name: "Newer local edit")
        try runTestSQL("UPDATE reader_outbox SET version = '11111111-1111-4111-8111-111111111111'", at: file)
        let pending = try await library.pendingCloudChanges().first!
        precondition(sent.version > pending.version)
        return (sent, pending)
    }

    private static func checkCatalogCrashRecovery(in directory: URL) async throws {
        for point in CatalogCrashPoint.allCases {
            let root = directory.appending(path: "Catalog Crash \(point.rawValue)")
            let (sent, pending) = try await prepareCatalogCrash(at: root)
            let writer = Process()
            writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            writer.arguments = ["--crash-during-catalog-replay", point.rawValue, root.path, sent.id, sent.version]
            try writer.run()
            writer.waitUntilExit()
            precondition(writer.terminationReason == .uncaughtSignal && writer.terminationStatus == SIGKILL)

            let library = ReaderLibrary(root: root)
            let page = try catalogCrashPage(collectionID: sent.id, version: sent.version)
            let expectedNames = Set(["Newer local edit", "Peer collection"])
            let afterCrash = try await library.snapshot()
            let checkpoint = try await library.cloudCheckpoint(catalogCrashAccount)
            if point == .committed {
                precondition(checkpoint == Data([2]) && Set(afterCrash.collections.map(\.name)) == expectedNames)
            } else {
                precondition(checkpoint == Data([1]) && afterCrash.collections.map(\.name) == ["Newer local edit"])
            }
            let recoveredInbox = try await library.advanceCloudCheckpoint(catalogCrashAccount, to: Data([2]))
            precondition(recoveredInbox == (point != .committed))
            _ = try await library.applyCloudCatalogPage(page, account: catalogCrashAccount, checkpoint: Data([2]))
            let recovered = try await library.snapshot()
            let outbox = try await library.pendingCloudChanges()
            let upload = try await library.prepareCloudUpload(for: pending)
            precondition(Set(recovered.collections.map(\.name)) == expectedNames && outbox == [pending])
            precondition(upload?.systemFields == page[0].systemFields)

            // A late receipt for the second send must not roll back a newer server version already read.
            let latest = ReaderCollection(id: pending.id, name: "Newer server edit")
            let later = ReaderRemoteRecord(change: try remote(latest, kind: .collection, id: latest.id,
                                                              version: "newer-server-version").change,
                                           systemFields: Data([3]))
            _ = try await library.applyCloudCatalogPage([later], account: catalogCrashAccount, checkpoint: Data([3]))
            let beforeReceipt = try await library.pendingCloudChanges()
            try await library.acknowledgeCloudChange(pending, systemFields: Data([9]))
            let afterReceipt = try await library.pendingCloudChanges()
            let base = try await library.cloudSystemFields(for: pending)
            precondition(afterReceipt == beforeReceipt && base == later.systemFields)
        }
    }

    private static func hasRedStroke(near point: CGPoint, on page: CGPDFPage) -> Bool {
        let width = 200, height = 260
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.drawPDFPage(page)
            for y in (Int(point.y) - 4)...(Int(point.y) + 4) {
                for x in (Int(point.x) - 4)...(Int(point.x) + 4) {
                    let index = ((height - 1 - y) * width + x) * 4
                    if Int(bytes[index]) > Int(bytes[index + 1]) + 60 { return true }
                }
            }
            return false
        }
    }

    @MainActor
    private static func checkPrinting(original: URL, book: ReaderBook, in directory: URL) async throws {
        let sourceBytes = try Data(contentsOf: original)
        guard let document = PDFDocument(data: sourceBytes), let page = document.page(at: 0) else {
            preconditionFailure("Could not open print fixture")
        }
        let printableMark = ReaderPDFMark(bookID: book.id, pageIndex: 0,
                                         bounds: CGRect(x: 20, y: 70, width: 100, height: 70), kind: .ink,
                                         contents: "Printable", color: .red,
                                         paths: [[CGPoint(x: 30, y: 90), CGPoint(x: 80, y: 90)]])
        var screenMark = printableMark
        screenMark.paths = [[CGPoint(x: 30, y: 120), CGPoint(x: 80, y: 120)]]
        let printable = ReaderPDFAnnotations.annotation(for: printableMark)!
        let screenOnly = ReaderPDFAnnotations.annotation(for: screenMark)!
        screenOnly.shouldPrint = false
        page.addAnnotation(printable)
        page.addAnnotation(screenOnly)

        let job = try ReaderPDFPrintJob(title: book.title)
        try await job.prepare(document)
        guard let output = PDFDocument(url: job.url), let printed = output.page(at: 0)?.pageRef else {
            preconditionFailure("Could not open print output")
        }
        precondition(output.pageCount == document.pageCount)
        precondition(hasRedStroke(near: CGPoint(x: 55, y: 90), on: printed))
        precondition(!hasRedStroke(near: CGPoint(x: 55, y: 120), on: printed))
        precondition(page.annotations.count == 2 && screenOnly.shouldDisplay && !screenOnly.shouldPrint)
        let unchanged = try Data(contentsOf: original) == sourceBytes
        precondition(unchanged)

        let restrictedURL = directory.appending(path: "Printing Prohibited.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 260)
        let options: [CFString: Any] = [kCGPDFContextOwnerPassword: "fixture-owner", kCGPDFContextUserPassword: "fixture-user",
                                        kCGPDFContextAccessPermissions: 0]
        guard let restricted = CGContext(restrictedURL as CFURL, mediaBox: &box, options as CFDictionary) else {
            preconditionFailure("Could not create restricted PDF")
        }
        restricted.beginPDFPage(nil)
        restricted.endPDFPage()
        restricted.closePDF()
        guard let locked = PDFDocument(url: restrictedURL) else { preconditionFailure("Could not open restricted PDF") }
        precondition(locked.isLocked && !ReaderPDFPrintJob.canPrint(locked))
        precondition(locked.unlock(withPassword: "fixture-user") && !ReaderPDFPrintJob.canPrint(locked))
        let denied = try ReaderPDFPrintJob(title: book.title)
        do {
            try await denied.prepare(locked)
            preconditionFailure("PDF print restriction was bypassed")
        } catch ReaderFailure.storage {
            precondition(!FileManager.default.fileExists(atPath: denied.url.path))
        }
    }

    @MainActor
    private static func checkPDFEditRecovery(root: URL, first: URL, second: URL) async throws {
        let library = ReaderLibrary(root: root)
        let book = try await library.importBook(from: first)
        let pages = ReaderPDFAnchor.originalPages(count: 2)
        guard let input = PDFDocument(url: first) else { preconditionFailure("Missing PDF edit fixture") }
        let field = PDFAnnotation(bounds: CGRect(x: 20, y: 170, width: 130, height: 24), forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "RecoverMe"
        field.widgetStringValue = "Form value before exit"
        input.page(at: 1)?.addAnnotation(field)
        let formSnapshot = root.appending(path: "Form Snapshot.pdf")
        precondition(input.write(to: formSnapshot))

        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        writer.arguments = ["--queue-pdf-edit-and-exit", root.path, book.id, formSnapshot.path]
        try writer.run()
        writer.waitUntilExit()
        precondition(writer.terminationReason == .exit && writer.terminationStatus == EXIT_SUCCESS)
        try FileManager.default.removeItem(at: formSnapshot)

        let reopened = ReaderLibrary(root: root)
        let queued = try await reopened.pendingPDFEdits(for: book.id)
        guard let edit = queued.first, queued.count == 1 else { preconditionFailure("The edit did not survive the process exit") }
        let limitedWriter = Process()
        limitedWriter.executableURL = writer.executableURL
        limitedWriter.arguments = ["--commit-pdf-edit-with-write-limit", root.path, book.id]
        try limitedWriter.run()
        limitedWriter.waitUntilExit()
        precondition(limitedWriter.terminationReason == .exit && limitedWriter.terminationStatus == EXIT_SUCCESS)
        let retryQueue = try await reopened.pendingPDFEdits(for: book.id)
        precondition(retryQueue.first?.id == edit.id && retryQueue.first?.prepared == nil && retryQueue.count == 1)

        let directory = root.appending(path: ReaderPendingPDFEdit.directory)
        let draft = directory.appending(path: edit.id.uuidString)
        let abandoned = directory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        try Data("Interrupted render".utf8).write(to: draft.appending(path: ReaderPendingPDFEdit.outputName))
        try await reopened.cleanUnqueuedPDFEditFiles()
        precondition(!FileManager.default.fileExists(atPath: abandoned.path) && FileManager.default.fileExists(atPath: draft.path))

        let databaseURL = root.appending(path: "Library.sqlite")
        try runTestSQL("""
            CREATE TRIGGER reject_pdf_revision BEFORE INSERT ON reader_records
            WHEN NEW.kind = 'pdfRevision' BEGIN SELECT RAISE(ABORT, 'simulated PDF publication failure'); END;
            """, at: databaseURL)
        do {
            _ = try await reopened.commitPDFEdit(edit)
            preconditionFailure("A failed publish marked the PDF edit as finished")
        } catch ReaderFailure.storage {}
        let afterFailure = try await reopened.snapshot()
        let pending = try await reopened.pendingPDFEdits(for: book.id)
        precondition(afterFailure.books.first?.pdfRevisionID == nil && pending.first?.prepared?.id == edit.id.uuidString)
        precondition(pending.first?.prepared?.pages == pages)
        try runTestSQL("DROP TRIGGER reject_pdf_revision", at: databaseURL)

        let recovered = ReaderLibrary(root: root)
        let firstSave = try await recovered.commitPDFEdit(edit)
        let again = try await recovered.commitPDFEdit(edit)
        precondition(firstSave.selected && again.revision == firstSave.revision && firstSave.revision == pending.first?.prepared)
        let installed = try await recovered.file(for: firstSave.revision)
        guard let pdf = PDFDocument(url: installed) else { preconditionFailure("Recovered PDF could not be opened") }
        precondition(pdf.page(at: 1)?.rotation == 90)
        precondition(pdf.page(at: 1)?.annotations.first { $0.fieldName == "RecoverMe" }?.widgetStringValue == "Form value before exit")
        try await recovered.drainClosedFileCleanup()
        precondition(!FileManager.default.fileExists(atPath: draft.path) && FileManager.default.fileExists(atPath: installed.path))

        let insert = try await recovered.queuePDFEdit(.insert(after: pages[1]), input: installed, inserted: second,
                                                      scope: book.generation, expectedParent: firstSave.revision.id, pages: pages)
        let competing = try await recovered.savePDFRevision(from: installed, bookID: book.id,
                                                             expectedParent: firstSave.revision.id, pages: pages)
        let branch = try await recovered.commitPDFEdit(insert)
        precondition(!branch.selected && branch.revision.parentID == firstSave.revision.id)
        precondition(branch.revision.pages.count == 5 && Array(branch.revision.pages.prefix(2)) == pages)
        let withBranch = try await recovered.snapshot()
        let revisions = try await recovered.pdfRevisions(for: book.id)
        precondition(withBranch.books.first?.pdfRevisionID == competing.id && revisions.count == 3)

        let discard = try await recovered.queuePDFEdit(.saveForm, input: installed, inserted: nil, scope: book.generation,
                                                       expectedParent: competing.id, pages: pages)
        try await recovered.discardPDFEdit(discard)
        let afterDiscard = try await recovered.pendingPDFEdits()
        precondition(afterDiscard.isEmpty)
        precondition(!FileManager.default.fileExists(atPath: directory.appending(path: discard.id.uuidString).path))

        let removed = try await recovered.queuePDFEdit(.blank(after: pages[0]), input: installed, inserted: nil,
                                                       scope: book.generation, expectedParent: competing.id, pages: pages)
        try await recovered.setRemoved(true, for: book.id)
        do {
            _ = try await recovered.commitPDFEdit(removed)
            preconditionFailure("Recovery modified a book in Recently Deleted")
        } catch ReaderFailure.missingBook {}
        let beforePermanent = try await recovered.pendingPDFEdits()
        precondition(beforePermanent.first?.id == removed.id)
        try await recovered.closeDeletedBook(book.generation)
        try await recovered.drainClosedFileCleanup()
        let afterPermanent = try await recovered.pendingPDFEdits()
        precondition(afterPermanent.isEmpty)
        precondition(!FileManager.default.fileExists(atPath: directory.appending(path: removed.id.uuidString).path))
    }

    private static func checkWriteLimitedPDFEdit(root: URL, bookID: String) async throws {
        let library = ReaderLibrary(root: root)
        let queue = try await library.pendingPDFEdits(for: bookID)
        guard let edit = queue.first, edit.prepared == nil else { preconditionFailure("Missing queued PDF edit") }

        let probe = root.appending(path: "File Size Limit Probe")
        let descriptor = Darwin.open(probe.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        precondition(descriptor >= 0)
        defer {
            _ = Darwin.close(descriptor)
            try? FileManager.default.removeItem(at: probe)
        }

        var original = rlimit()
        precondition(getrlimit(RLIMIT_FSIZE, &original) == 0)
        var limited = original
        limited.rlim_cur = 512
        signal(SIGXFSZ, SIG_IGN)
        precondition(setrlimit(RLIMIT_FSIZE, &limited) == 0)
        defer { precondition(setrlimit(RLIMIT_FSIZE, &original) == 0) }
        var byte: UInt8 = 0
        precondition(pwrite(descriptor, &byte, 1, 512) == -1 && errno == EFBIG)

        do {
            _ = try await library.commitPDFEdit(edit)
            preconditionFailure("The size-limited process published a PDF revision")
        } catch {
            let snapshot = try await library.snapshot()
            let revisions = try await library.pdfRevisions(for: bookID)
            guard let book = snapshot.books.first(where: { $0.id == bookID }) else { preconditionFailure("Missing original PDF") }
            let file = try await library.file(for: book)
            precondition(book.pdfRevisionID == nil && revisions.isEmpty && PDFDocument(url: file)?.pageCount == edit.pages.count)
        }
    }

    private static func runTestSQL(_ sql: String, at url: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let database
        else { throw ReaderFailure.storage("Could not open the fixture database") }
        defer { sqlite3_close(database) }
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ReaderFailure.storage(String(cString: sqlite3_errmsg(database)))
        }
    }

    private static func checkImportIOErrors(root: URL, source: URL) async throws {
        let library = ReaderLibrary(root: root)
        let unreadable = root.deletingLastPathComponent().appending(path: "Unreadable.pdf")
        let manager = FileManager.default
        try manager.copyItem(at: source, to: unreadable)
        try manager.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        if geteuid() != 0 {
            do {
                _ = try await library.importBook(from: unreadable)
                preconditionFailure("An unreadable source was imported")
            } catch ReaderFailure.importPermissionDenied {}
        }
        let missing = root.deletingLastPathComponent().appending(path: "Missing.pdf")
        do {
            _ = try await library.importBook(from: missing)
            preconditionFailure("A missing source was imported")
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
        let booksDirectory = root.appending(path: "Books")
        let temporaryFiles = try manager.contentsOfDirectory(atPath: booksDirectory.path)
        precondition(temporaryFiles.isEmpty)
        _ = try await library.importBook(from: source)

        let wrapped = CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: POSIXError(.ENOSPC)])
        guard case ReaderFailure.insufficientStorage = ReaderFailure.importFailure(from: wrapped) else {
            preconditionFailure("The disk-full reason was lost when wrapping a file error")
        }
        let offline = CocoaError(.fileReadUnknown, userInfo: [
            NSUnderlyingErrorKey: URLError(.notConnectedToInternet)
        ])
        guard case ReaderFailure.importSourceUnavailable = ReaderFailure.importFailure(from: offline) else {
            preconditionFailure("The file-provider offline reason was lost")
        }
    }

    private static func checkCoordinatedImport(root: URL, source: URL) async throws {
        let library = ReaderLibrary(root: root)
        let incoming = root.deletingLastPathComponent().appending(path: "Coordinated Original.pdf")
        try FileManager.default.copyItem(at: source, to: incoming)
        let request = ReaderImportSource(incoming)
        do {
            let presenter = HeldImportFile(url: incoming)
            NSFileCoordinator.addFilePresenter(presenter)
            defer {
                presenter.release()
                NSFileCoordinator.removeFilePresenter(presenter)
            }
            let pending = Task { try await library.importBook(from: request) }
            for _ in 0..<100 where !presenter.isHolding {
                try await Task.sleep(for: .milliseconds(50))
            }
            precondition(presenter.isHolding, "Import did not ask the file presenter for read access")
            let duringRead = try await library.snapshot()
            precondition(duringRead.books.isEmpty)
            pending.cancel()
            presenter.release()
            do {
                _ = try await pending.value
                preconditionFailure("Cancelling a coordinated import published a book")
            } catch is CancellationError {}
        }
        let untouched = try await library.snapshot()
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Books").path)
        precondition(untouched.books.isEmpty && files.isEmpty)
        let retried = try await library.importBook(from: request)
        let managed = try await library.file(for: retried)
        try FileManager.default.removeItem(at: incoming)
        let copied = try Data(contentsOf: managed)
        let expected = try Data(contentsOf: source)
        precondition(copied == expected)
        print("Coordinated reader import kept the library responsive, cancelled cleanly and retried")
    }

    @MainActor
    private static func checkFullVolume(_ volume: URL) async throws {
        let values = try volume.resourceValues(forKeys: [.volumeURLKey, .volumeTotalCapacityKey])
        guard let mountedRoot = values.allValues[.volumeURLKey] as? URL,
              mountedRoot.standardizedFileURL.path == volume.standardizedFileURL.path,
              volume.lastPathComponent.hasPrefix("ReaderQA-"),
              let capacity = values.volumeTotalCapacity, (64 * 1024 * 1024...128 * 1024 * 1024).contains(capacity)
        else { throw ReaderFailure.storage("Expected a mounted ReaderQA test volume of 64–128 MiB.") }

        let fixtures = FileManager.default.temporaryDirectory.appending(path: "ReaderFixtures-\(UUID())")
        let root = volume.appending(path: "Library-\(UUID())")
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixtures) }
        let library = ReaderLibrary(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = fixtures.appending(path: "Original.pdf")
        let incoming = fixtures.appending(path: "New Book.pdf")
        // APFS may reserve a few MiB after the filler hits ENOSPC. Both PDFs and the catalog write exceed that reserve.
        let raster = try makeFullVolumeRaster()
        try makePDF(source, pages: 2, raster: raster)
        try makePDF(incoming, pages: 3, raster: raster)
        let downloadRoot = root.appending(path: "Cloud Download")
        try await ReaderCloudAssetJournalTests.checkFullVolumeDownload(
            downloadRoot, pdf: incoming, fixtures: fixtures, fillVolume: fillTestVolume(with:)
        )
        let book = try await library.importBook(from: source)
        let collection = try await library.addCollection(name: "Saved Collection")
        let original = try await library.file(for: book)
        let originalBytes = try Data(contentsOf: original)
        guard let input = PDFDocument(url: source) else { preconditionFailure("Missing PDF edit fixture") }
        let field = PDFAnnotation(bounds: CGRect(x: 20, y: 170, width: 130, height: 24), forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "RecoverMe"
        field.widgetStringValue = "Draft preserved through disk full"
        input.page(at: 1)?.addAnnotation(field)
        let formSnapshot = fixtures.appending(path: "Form.pdf")
        precondition(input.write(to: formSnapshot))
        let pages = ReaderPDFAnchor.originalPages(count: 2)
        let edit = try await library.queuePDFEdit(.rotate([pages[1]], 90), input: formSnapshot, inserted: nil,
                                                  scope: book.generation, expectedParent: nil, pages: pages)
        let pendingBefore = try await library.pendingCloudChanges()
        let originals = root.appending(path: "Books")
        let filler = root.appending(path: "Space Pressure")
        try fillTestVolume(with: filler)
        defer { try? FileManager.default.removeItem(at: filler) }

        do {
            _ = try await library.importBook(from: incoming)
            preconditionFailure("Import succeeded after the volume returned ENOSPC")
        } catch ReaderFailure.insufficientStorage {}
        let filesAfterImport = try FileManager.default.contentsOfDirectory(atPath: originals.path)
        precondition(filesAfterImport == [original.lastPathComponent])
        print("Full volume: import surfaced insufficient storage and removed its staging file")

        do {
            _ = try await library.commitPDFEdit(edit)
            preconditionFailure("PDF edit committed after the volume returned ENOSPC")
        } catch {
            let pending = try await library.pendingPDFEdits(for: book.id)
            let revisions = try await library.pdfRevisions(for: book.id)
            precondition(pending.map(\.id) == [edit.id] && pending.first?.prepared == nil && revisions.isEmpty)
        }

        do {
            let database = try ReaderDatabase(url: root.appending(path: "Library.sqlite"))
            do {
                try database.transaction {
                    let partial = ReaderCollection(name: "Uncommitted Collection")
                    try database.save(partial, kind: .collection, id: partial.id)
                    var oversized = collection
                    oversized.name = String(repeating: "large data ", count: 1_048_576)
                    try database.save(oversized, kind: .collection, id: collection.id)
                }
                preconditionFailure("SQLite committed after the volume returned ENOSPC")
            } catch ReaderFailure.insufficientStorage {}
        }
        let pendingAfter = try await library.pendingCloudChanges()
        let snapshotBeforeRecovery = try await library.snapshot()
        precondition(snapshotBeforeRecovery.books.map(\.id) == [book.id]
                     && snapshotBeforeRecovery.books.first?.pdfRevisionID == nil
                     && snapshotBeforeRecovery.collections.map(\.id) == [collection.id]
                     && pendingAfter == pendingBefore)
        print("Full volume: PDF draft and original survived; SQLite rolled back the catalog and outbox")

        try FileManager.default.removeItem(at: filler)
        let recovered = ReaderLibrary(root: root)
        let saved = try await recovered.commitPDFEdit(edit)
        let finished = try await recovered.pendingPDFEdits(for: book.id)
        let output = try await recovered.file(for: saved.revision)
        let originalAfter = try Data(contentsOf: original)
        guard let rendered = PDFDocument(url: output), let savedPage = rendered.page(at: 1) else {
            preconditionFailure("Recovered PDF could not be opened")
        }
        precondition(saved.selected && finished.isEmpty && originalBytes == originalAfter
                     && savedPage.rotation == 90
                     && savedPage.annotations.first(where: { $0.fieldName == "RecoverMe" })?.widgetStringValue
                        == field.widgetStringValue)
        try await recovered.renameCollection(collection, name: "Renamed After Recovery")
        _ = try await recovered.importBook(from: incoming)
        let snapshot = try await recovered.snapshot()
        precondition(snapshot.books.count == 2 && snapshot.collections.first?.name == "Renamed After Recovery")
        print("Recovered volume: SQLite accepted writes, import succeeded, and the PDF draft retained its rotation and form")
    }

    private static func fillTestVolume(with file: URL) throws {
        let fd = try file.path.withCString { path in
            let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return descriptor
        }
        defer { _ = Darwin.close(fd) }
        let bytes = [UInt8](repeating: 0xA5, count: 256 * 1024)
        try bytes.withUnsafeBytes { data in
            for size in [data.count, 4 * 1024] {
                while true {
                    let written = Darwin.write(fd, data.baseAddress, size)
                    if written > 0 { continue }
                    if written < 0 && errno == EINTR { continue }
                    if written < 0 && errno == ENOSPC { break }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    private static func makeFullVolumeRaster() throws -> CGImage {
        let width = 2048
        var pixels = Data(count: width * width * 4)
        pixels.withUnsafeMutableBytes { bytes in
            var state: UInt32 = 0xF26AC145
            for index in bytes.bindMemory(to: UInt32.self).indices {
                state ^= state << 13
                state ^= state >> 17
                state ^= state << 5
                bytes.storeBytes(of: state, toByteOffset: index * 4, as: UInt32.self)
            }
        }
        guard let buffer = CGDataProvider(data: pixels as CFData),
              let raster = CGImage(width: width, height: width, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: buffer, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw CocoaError(.fileWriteUnknown) }
        return raster
    }

    private static func checkPublicationImport(in root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let libraryRoot = root.appending(path: "Library")
        let library = ReaderLibrary(root: libraryRoot)
        let valid = try makeEPUB(in: root, name: "Renamed Book")
        let book = try await library.importBook(from: valid)
        precondition(book.format == .epub && book.title == "书内标题" && book.author == "Archive Author")
        precondition(book.originalTitle == book.title && book.originalAuthor == book.author && book.language == "zh")
        guard let cover = book.coverPreview, ReaderPublicationMetadata.isDisplayableCover(cover),
              let image = CGImageSourceCreateWithData(cover as CFData, nil),
              let decoded = CGImageSourceCreateImageAtIndex(image, 0, nil) else { preconditionFailure("Missing EPUB cover") }
        precondition(decoded.width == 144 && decoded.height == 288)
        let firstChanges = try await library.pendingCloudChanges()
        guard let firstChange = firstChanges.first(where: { $0.kind == .book && $0.id == book.id }) else {
            preconditionFailure("Missing first book catalog record")
        }
        try await checkCloudOnlyPublication(in: root, book: book, first: firstChange)
        try await library.updateMetadata(book.id, title: "My Title", author: "My Author")
        let duplicate = try await library.importBook(from: valid)
        precondition(duplicate.id == book.id && duplicate.title == "My Title" && duplicate.author == "My Author")
        precondition(duplicate.originalTitle == book.title && duplicate.originalAuthor == book.author && duplicate.coverPreview == cover)

        let missingSection = try makeEPUB(in: root, name: "Missing Chapter", omitChapter: true)
        let protected = try makeEPUB(in: root, name: "Protected", algorithm: "http://www.w3.org/2001/04/xmlenc#aes256-cbc")
        let oversized = try makeEPUB(in: root, name: "Oversized Expansion", largeResource: true)
        let prefix = root.appending(path: "Truncated.epub")
        try Data(contentsOf: valid).prefix(58).write(to: prefix)
        try checkNativeEPUBPackage(in: root, valid: valid, protected: protected, oversized: oversized, truncated: prefix)
        try await checkNativeEPUBChapter(in: root)
        try checkNativeEPUBLayout(in: root)
        try checkNativeEPUBTranslation(in: root)
        try checkSharedChineseWords(in: root)
        try await checkNativeEPUBSpeech(in: root)
        try await checkNativeEPUBSpeechLanguages(in: root)
        try await checkMarkdownPreviewReading()
        try await checkReaderAIHistory(in: root.appending(path: "AI History"))
        try checkNativeEPUBCombinedText(in: root)
        try checkNativeEPUBVerticalLineBreaks(in: root)
        try checkNativeEPUBMixedWritingModes(in: root)
        try checkNativeEPUBFloatingImages(in: root)
        try checkNativeEPUBFloatingFigures(in: root)
        try checkNativeEPUBDelayedImageDimensions(in: root)
        try checkNativeEPUBSpanningImages(in: root)
        try checkNativeEPUBImageAlternatives(in: root)
        try checkNativeEPUBFonts(in: root)
        try checkNativeKF8Fonts(in: root)
        try checkNativeEPUBMath(in: root)
        try checkNativeEPUBTables(in: root)
        try await checkNativeEPUBTableResume(in: root)
        try checkNativeEPUBFixedPages(in: root)
        try checkNativeEPUBSVGText(in: root)
        try checkNativeEPUBSVGRaster(in: root)
        try checkNativeEPUBFixedImageAlternatives(in: root)
        try await checkNativeEPUBFixedSpreads(in: root)
        try checkNativeEPUBAnchors(in: root)
        try await checkNativeEPUBChapterPath(in: root)
        try await checkNativeEPUBApproximateResume(in: root)
        try await checkNativeEPUBSpineSelection(in: root)
        try checkKF8TextSource()
        let forged = root.appending(path: "Truncated.azw3")
        var header = Data(repeating: 0, count: 136)
        header.replaceSubrange(60..<68, with: "BOOKMOBI".utf8)
        header[77] = 1
        header[81] = 90
        header.replaceSubrange(106..<110, with: "MOBI".utf8)
        header[129] = 8
        try header.write(to: forged)

        for invalid in [prefix, missingSection] {
            do {
                _ = try await library.importBook(from: invalid)
                preconditionFailure("A damaged publication reached the library: \(invalid.lastPathComponent)")
            } catch ReaderFailure.invalidFormat {}
        }
        do {
            _ = try await library.importBook(from: forged)
            preconditionFailure("A truncated KF8 book reached the library")
        } catch ReaderFailure.damagedKindleBook {}
        do {
            _ = try await library.importBook(from: protected)
            preconditionFailure("A protected EPUB reached the library")
        } catch ReaderFailure.protectedBook {}
        do {
            _ = try await library.importBook(from: oversized)
            preconditionFailure("An EPUB exceeding the expansion limit reached the library")
        } catch ReaderFailure.publicationResourceLimit {}
        let records = try await library.snapshot()
        let originals = try FileManager.default.contentsOfDirectory(atPath: libraryRoot.appending(path: "Books").path)
        precondition(records.books.map(\.id) == [book.id] && originals == ["\(book.id).epub"])

        let obfuscated = try makeEPUB(in: root, name: "Obfuscated Font", algorithm: "http://www.idpf.org/2008/embedding")
        let recovered = try await library.importBook(from: obfuscated)
        precondition(recovered.id != book.id && recovered.title == book.title)
        let brokenCover = try makeEPUB(in: root, name: "Broken Cover", damagedCover: true)
        let coverless = try await library.importBook(from: brokenCover)
        precondition(coverless.title == book.title && coverless.coverPreview == nil)
        try await checkGroupedOutline(in: root)
        try await checkChapterResume(in: root)
        try await checkViewportResume(in: root)
        try await checkVerticalPublicationLayout(in: root)
        checkEbookPositionBarTargets()
        checkEbookHistoryRequests()
        try checkContinuousChapterFrames(in: root)
        try await checkFootnoteHistory(in: root)
        try await checkWebExcerptCitation(in: root, fixedLayout: false)
        try await checkWebExcerptCitation(in: root, fixedLayout: true)
        try await checkRubySearch(in: root)
        try await checkWebSearchNavigation(in: root)
        try await checkNativeRubySearch(in: root)
        try checkNativeRubyAccessibility(in: root)
        try await checkLongSelection(in: root)
        try await checkMOBIPublications(in: root)
        if let fixture = ProcessInfo.processInfo.environment["SYNOMANCER_READER_KF8_TEST_FILE"] {
            let url = URL(fileURLWithPath: fixture)
            try checkLargeNativeKF8(url)
            let kindle = try await library.importBook(from: url)
            precondition(kindle.format == .azw3)
            try await checkDerivedEPUB(in: root, library: library, kindle: kindle, epub: valid, invalid: missingSection)
            if let preview = kindle.coverPreview {
                precondition(ReaderPublicationMetadata.isDisplayableCover(preview))
                print("KF8 publication import and cover passed")
            } else {
                print("KF8 publication import passed")
            }
        }
    }

    private static func checkReaderAIHistory(in root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appending(path: "Fixture.pdf")
        try makePDF(original, pages: 1)
        let macRoot = root.appending(path: "Mac")
        let mac = ReaderLibrary(root: macRoot)
        let pad = ReaderLibrary(root: root.appending(path: "iPad"))
        let book = try await mac.importBook(from: original)
        let source = ReaderAIConversationSource.book(book.generation, revision: nil)
        let bookRecord = try await mac.pendingCloudChanges().first { $0.kind == .book }!
        func deliver(_ changes: [ReaderPendingChange], to peer: ReaderLibrary, checkpoint: UInt8) async throws {
            let records = changes.map { ReaderRemoteRecord(change: $0, systemFields: Data([checkpoint])) }
            _ = try await peer.applyCloudCatalogPage(records, account: "reader-ai-fixture", checkpoint: Data([checkpoint]))
        }
        try await deliver([bookRecord], to: pad, checkpoint: 1)

        func turn(_ question: String, parent: ReaderAIRecordedTurn? = nil, generation: Int = 0) -> ReaderAIRecordedTurn {
            .init(id: UUID(), source: source, generation: generation, parentID: parent?.id, createdAt: .now,
                  question: question, answer: "    sample\r\n\r\n🚄 Cafe\u{0301} $x_i^2$  \r\n")
        }
        let start = turn("Mac first"), independent = turn("iPad first")
        let macReply = turn("Mac reply", parent: start)
        _ = try await mac.saveAIConversationTurn(start)
        _ = try await mac.saveAIConversationTurn(macReply)
        _ = try await pad.saveAIConversationTurn(independent)
        let macChanges = try await mac.pendingCloudChanges().filter { $0.kind == .aiTurn }
        let startRecord = macChanges.first { $0.id == start.recordID }!
        let childRecord = macChanges.first { $0.id == macReply.recordID }!
        try await deliver([childRecord], to: pad, checkpoint: 2)
        let missingParent = try await pad.aiConversation(source)
        precondition(missingParent.turns.map(\.id) == [independent.id])
        try await deliver([startRecord, childRecord], to: pad, checkpoint: 3)
        let padReply = turn("iPad reply", parent: start)
        _ = try await pad.saveAIConversationTurn(padReply)
        let padChanges = try await pad.pendingCloudChanges().filter { $0.kind == .aiTurn }
        try await deliver(padChanges + padChanges, to: mac, checkpoint: 4)
        for peer in [ReaderLibrary(root: macRoot), pad] {
            let snapshot = try await peer.aiConversation(source)
            precondition(Set(snapshot.heads.map(\.id)) == Set([macReply.id, independent.id, padReply.id]))
            precondition(snapshot.branch(endingAt: macReply.id) == [start, macReply])
            precondition(snapshot.branch(endingAt: padReply.id) == [start, padReply])
        }

        _ = try await mac.closeAIConversation(source, generation: 0)
        _ = try await pad.closeAIConversation(source, generation: 0)
        let macClosure = try await mac.pendingCloudChanges().first { $0.kind == .aiClosure }!
        let padClosure = try await pad.pendingCloudChanges().first { $0.kind == .aiClosure }!
        precondition(macClosure.id == padClosure.id && ReaderCloudMerge.equivalent(macClosure.payload, padClosure.payload))
        let nextMac = turn("New Mac question", generation: 1), nextPad = turn("New iPad question", generation: 1)
        _ = try await mac.saveAIConversationTurn(nextMac)
        _ = try await pad.saveAIConversationTurn(nextPad)
        let nextMacChange = try await mac.pendingCloudChanges().first { $0.id == nextMac.recordID }!
        let nextPadChange = try await pad.pendingCloudChanges().first { $0.id == nextPad.recordID }!
        try await deliver([macClosure, nextMacChange, startRecord, childRecord], to: pad, checkpoint: 5)
        try await deliver([nextPadChange, padClosure] + padChanges, to: mac, checkpoint: 6)
        do {
            _ = try await mac.saveAIConversationTurn(turn("Late completion", parent: start))
            preconditionFailure("A cleared conversation accepted a late answer")
        } catch ReaderAIConversationError.changed {}
        for peer in [mac, pad] {
            let snapshot = try await peer.closeAIConversation(source, generation: 0)
            precondition(snapshot.generation == 1 && Set(snapshot.turns.map(\.id)) == Set([nextMac.id, nextPad.id]))
        }
        let replica = ReaderLibrary(root: root.appending(path: "New Device"))
        try await deliver([bookRecord, nextMacChange], to: replica, checkpoint: 7)
        let waiting = try await replica.aiConversation(source)
        precondition(waiting.generation == 0 && waiting.turns.isEmpty)
        try await deliver([macClosure, startRecord], to: replica, checkpoint: 8)
        let activated = try await replica.aiConversation(source)
        precondition(activated.generation == 1 && activated.turns == [nextMac])

        let backup = try await mac.freezeBackup()
        let package = try await ReaderBackupArchive.create(from: backup)
        let contents = try ReaderBackupArchive.read(package.url)
        try await mac.setRemoved(true, for: book.id)
        try await mac.closeDeletedBook(book.generation)
        let restore = try await mac.previewRestore(contents)
        try await mac.restoreBackup(restore, replaceConflicts: false)
        let restoredBook = try await mac.snapshot().books.first!
        precondition(restoredBook.generation.number == 1)
        let restoredScope = ReaderAIConversationSource.book(restoredBook.generation, revision: nil)
        try await deliver([startRecord, nextMacChange, macClosure], to: mac, checkpoint: 9)
        let restored = try await mac.aiConversation(restoredScope)
        precondition(restored.generation == 1 && Set(restored.turns.map(\.id)) == Set([nextMac.id, nextPad.id]))
        precondition(restored.turns.allSatisfy { $0.answer.utf8.elementsEqual(nextMac.answer.utf8) })
        print("Reader AI history retained offline branches, held late parents, rejected retired turns, and remapped backup history")
    }

    private static func checkSharedChineseWords(in root: URL) throws {
        let cases: [(String, [(String, Range<Int>)])] = [
            ("我们乘坐火车，又看见火车进站。", [("火车", 4..<6), ("火车", 10..<12)]),
            ("我们研究生命起源。", [("研究", 2..<4), ("生命", 4..<6)]),
            ("🚄搭乘火車。", [("火車", 4..<6)]),
            ("三名研究生物色导师。", [("研究生", 2..<5)]),
            ("三名研究生物色導師。", [("研究生", 2..<5)]),
            ("他们研究生物多样性。", [("生物", 4..<6)]),
            ("他們研究生物多樣性。", [("生物", 4..<6)]),
            ("她梳理头发。", [("头发", 3..<5)]),
            ("她梳理頭髮。", [("頭髮", 3..<5)]),
            ("城市发展很快。", [("发展", 2..<4)]),
            ("城市發展很快。", [("發展", 2..<4)]),
            ("中，𰀀\u{E0100}。", [("𰀀\u{E0100}", 2..<6)]),
        ]
        let plain = cases.map(\.0)
        let markup = "<html><body lang=\"zh\">" + plain
            .map { "<p>" + $0.replacingOccurrences(of: "火车", with: "火<strong>车</strong>") + "</p>" }
            .joined() + "<p>火<br/>車</p></body></html>"
        let file = try makeEPUB(in: root, name: "Shared Chinese Words", chapterMarkup: markup)
        let chapter = try ReaderEPUBPackage(file: file).chapter(at: 0)
        let source = chapter.text.string as NSString
        let markdown = ReaderMarkdownDocument(plain
            .map { $0.replacingOccurrences(of: "火车", with: "火**车**") }
            .joined(separator: "\r\n\r\n") + "\r\n\r\n火\r\n車")
        precondition(chapter.text.paragraphs.count == cases.count + 1 && markdown.blocks.count == cases.count + 1)
        for (index, item) in cases.enumerated() {
            let epubStart = chapter.text.paragraphs[index].lowerBound
            let noteStart = markdown.blocks[index].range.lowerBound
            for (term, target) in item.1 {
                let epub = (epubStart + target.lowerBound)..<(epubStart + target.upperBound)
                let note = (noteStart + target.lowerBound)..<(noteStart + target.upperBound)
                precondition(source.substring(with: NSRange(epub)) == term)
                for offset in target {
                    precondition(chapter.word(at: epubStart + offset) == epub, "EPUB word \(term) in \(item.0)")
                    let selected = markdown.chineseWord(at: noteStart + offset)
                    precondition(selected == NSRange(note), "Markdown word \(term) in \(item.0)")
                    precondition((markdown.text as NSString).substring(with: selected!) == term)
                }
            }
        }
        let split = chapter.text.paragraphs.last!
        let noteSplit = markdown.blocks.last!.range
        for offset in [split.lowerBound, split.upperBound - 1] { precondition(chapter.word(at: offset) == split) }
        for offset in [noteSplit.lowerBound, noteSplit.upperBound - 1] {
            precondition(markdown.chineseWord(at: offset) == NSRange(noteSplit))
        }
        let marked = markdown.chineseWord(at: markdown.blocks[0].range.lowerBound + 11)!
        let runs = markdown.sourceRanges(in: marked)!
        precondition(runs.map { (markdown.source as NSString).substring(with: NSRange($0)) } == ["火", "车"])
        precondition(ReaderWordSelection.chineseWord(in: "生命", paragraph: 0..<2, at: 0, language: "ja") == nil)
        precondition(ReaderWordSelection.chineseWord(in: "生命。", paragraph: 0..<3, at: 2) == nil)
        print("Shared Chinese words preserve contextual Simplified and Traditional ranges, graphemes and EPUB/Markdown mapping (rules v\(ReaderWordSelection.version))")
    }

    private static func checkNativeEPUBTranslation(in root: URL) throws {
        let longParagraph = String(repeating: "甲说春风来了，乙说燕子归来。", count: 85)
        let markup = """
        <html><body>
        <p>我们乘坐火<br/>车，又看见火车进站。</p><p>明天继续旅行。</p>
        <p>Re-read  the<br/>book. Inter&#173;<br/>national re-<br/>writing.</p>
        <p>\(longParagraph)</p><p>丙在记录。</p>
        </body></html>
        """
        let file = try makeEPUB(in: root, name: "Native Translation", chapterMarkup: markup)
        let book = try ReaderEPUBPackage(file: file)
        let chapter = try book.chapter(at: 0)
        let text = chapter.text
        let source = text.string as NSString
        let lower = source.range(of: "乘").location
        let upper = NSMaxRange(source.range(of: "明天继续"))
        let firstEnd = NSMaxRange(source.range(of: "进站。"))
        precondition(text.translationText(in: lower..<firstEnd) == "乘坐火车，又看见火车进站。")
        precondition(text.translationText(in: lower..<upper) == "乘坐火车，又看见火车进站。\n明天继续")
        precondition(text.translationText(in: NSMaxRange(source.range(of: "进站。"))..<upper) == "明天继续")
        let english = source.range(of: "Re-read").location..<NSMaxRange(source.range(of: "writing."))
        precondition(text.translationText(in: english) == "Re-read the book. International re-writing.")
        precondition(source.substring(with: NSRange(english)) == "Re-read the\nbook. Inter\u{00AD}\nnational re-\nwriting.")
        let long = source.range(of: longParagraph)
        let end = NSMaxRange(source.range(of: "丙在记"))
        for columns: ReaderWebAppearance.Columns in [.single, .double] {
            let width: CGFloat = columns == .double ? 630 : 270
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: CGSize(width: width, height: 240), appearance: .init(columns: columns)))
            let start = long.location + 1
            precondition(layout.pageIndex(forLogicalOffset: start)! < layout.pageIndex(forLogicalOffset: end)!)
            precondition(text.translationText(in: start..<end) == String(longParagraph.dropFirst()) + "\n丙在记")
        }
        print("Native EPUB translation kept selected paragraph boundaries across line breaks, columns and pages")
    }

    @MainActor
    private static func checkNativeEPUBSpeech(in root: URL) async throws {
        enum ReadError: Error { case unavailable }
        let url = try makeEPUB(in: root, name: "Native Speech",
                               chapterMarkup: "<html><body lang='zh-Hans'><p>甲一转身。二转身。</p></body></html>",
                               notesMarkup: "<html><body lang='zh-Hans'><p>乙一靠岸。</p><p>乙二入城。</p></body></html>",
                               notesLinear: true)
        let publication = try ReaderEPUBPackage(file: url)
        let first = try publication.chapter(at: 0)
        let second = try publication.chapter(at: 1)
        try await checkSharedChapterReads(second)
        let offset = (first.text.string as NSString).range(of: "二").location
        let start = SpeechReadingStream.Position(section: 0, offset: offset)
        let end = SpeechReadingStream.Position(section: 1, offset: 3)
        var loads: [Int] = []
        let selected = ReaderEPUBSpeech(start: start, end: end, publication: publication, currentChapter: first) { index in
            loads.append(index)
            if loads.count == 1 { throw ReadError.unavailable }
            return try publication.chapter(at: index)
        }
        var stream = selected.stream()
        let firstRequest = stream.request()!
        precondition(stream.request() == nil)
        let firstSegment = try await stream.load(stream.position)!
        precondition(firstSegment.text == "二转身。" && firstSegment.start == start && firstSegment.language == "zh-Hans")
        precondition(stream.receive(firstSegment, for: firstRequest))
        precondition(stream.position == start && loads.isEmpty)
        precondition(stream.startSegment()?.text == "二转身。" && stream.startSegment() == nil)
        precondition(stream.position == start)
        stream.completeSegment()
        let completed = stream.position
        precondition(completed == firstSegment.end && loads.isEmpty)
        stream.completeSegment()
        precondition(stream.position == completed)

        let failed = stream.request()!
        do {
            _ = try await stream.load(stream.position)
            preconditionFailure("The first read of the second chapter must fail")
        } catch ReadError.unavailable { precondition(stream.fail(failed)) }
        precondition(stream.position == completed && stream.retry() && !stream.retry())
        let retry = stream.request()!
        precondition(retry != failed && stream.request() == nil)
        precondition(!stream.receive(firstSegment, for: failed) && !stream.fail(failed))
        let secondSegment = try await stream.load(stream.position)!
        precondition(secondSegment.text == "乙一靠" && secondSegment.end == end && loads == [1, 1])
        precondition(stream.receive(secondSegment, for: retry) && !stream.receive(secondSegment, for: retry))
        precondition(stream.position == completed && stream.startSegment()?.text == "乙一靠")
        stream.completeSegment()
        let exhausted = try await stream.load(stream.position)
        precondition(exhausted == nil && stream.position == end && loads == [1, 1])

        let rest = ReaderEPUBSpeech(start: start, end: nil, publication: publication, currentChapter: first) {
            try publication.chapter(at: $0)
        }
        var cursor = start
        var spoken: [String] = []
        while let segment = try await rest.segment(after: cursor) {
            spoken.append(segment.text)
            cursor = segment.end
        }
        precondition(spoken == ["二转身。", "乙一靠岸。", "乙二入城。"])
        let lastCharacter = SpeechReadingStream.Position(section: 1, offset: second.text.length - 1)
        let last = try await rest.segment(after: lastCharacter)
        precondition(last?.text == "。" && last?.end.offset == second.text.length)
        let layout = try ReaderEPUBLayout(package: publication, chapter: second,
            configuration: .init(viewport: CGSize(width: 420, height: 360), appearance: .init(columns: .single)))
        let bank = (second.text.string as NSString).range(of: "岸")
        for cluster in [bank.location..<NSMaxRange(bank), (second.text.length - 1)..<second.text.length] {
            let rect = layout.selectionRects(for: cluster, onPage: 0).first!
            for proportion in [0.2, 0.8] {
                let point = CGPoint(x: rect.minX + rect.width * proportion, y: rect.midY)
                precondition(layout.sourceCharacter(at: point, onPage: 0) == cluster,
                             "Narration point must select the same grapheme on either side of its center")
            }
        }
        let bankRect = layout.selectionRects(for: bank.location..<NSMaxRange(bank), onPage: 0).first!
        let hit = layout.sourceCharacter(at: CGPoint(x: bankRect.maxX - 1, y: bankRect.midY), onPage: 0)!
        let fromHit = try await rest.segment(after: .init(section: 1, offset: hit.lowerBound))
        precondition(fromHit?.text == "岸。")
        try await checkNarrationViewport(file: url, root: root)
        print("Native ebook speech continued across chapters, retried the unread position and stopped at the selection endpoint")
    }

    @MainActor
    private static func checkNativeEPUBSpeechLanguages(in root: URL) async throws {
        let mixed = """
            <html><body xml:lang="zh-Hans">
              <p>甲<span lang="en">co&#xAD;<b lang="EN">operate</b> <i xml:lang="fr" lang="de">bonjour</i> again</span>乙。</p>
              <p><span lang="en">Cafe</span><span lang="fr">&#x301; salut</span>尾。</p>
              <p>公式<math xmlns="http://www.w3.org/1998/Math/MathML" alttext="fraction" xml:lang="en"><mfrac><mi>x</mi><mi>y</mi></mfrac></math>结束。</p>
            </body></html>
            """
        let empty = "<html><body/></html>"
        let spaces = "<html><body><pre> &#xA0;   </pre></body></html>"
        let last = "<html><body lang='zh-Hant'><p>船返港。</p></body></html>"
        let url = try makeEPUB(in: root, name: "Multilingual Native Speech", chapterMarkup: mixed,
                               notesMarkup: empty, notesLinear: true, additionalChapters: [spaces, last, empty])
        let publication = try ReaderEPUBPackage(file: url)
        let first = try publication.chapter(at: 0)
        let source = first.text.string as NSString
        let start = SpeechReadingStream.Position(section: 0, offset: 0)
        let target = SpeechReadingStream.Position(section: 3, offset: 2)
        var loads: [Int] = []
        let speech = ReaderEPUBSpeech(start: start, end: nil, publication: publication, currentChapter: first) { index in
            loads.append(index)
            return try publication.chapter(at: index)
        }
        var cursor = start
        var spoken: [String] = []
        var languages: [String?] = []
        while let segment = try await speech.segment(after: cursor) {
            precondition(segment.start >= cursor && segment.end > segment.start)
            if segment.start.section == 0 {
                let original = source.substring(with: NSRange(segment.start.offset..<segment.end.offset))
                precondition(segment.text == original.replacingOccurrences(of: "\u{00AD}", with: ""))
            }
            spoken.append(segment.text.trimmingCharacters(in: .whitespacesAndNewlines))
            languages.append(segment.language)
            cursor = segment.end
        }
        precondition(spoken == ["甲", "cooperate", "bonjour", "again", "乙。", "Cafe\u{301}", "salut", "尾。",
                                "公式", "fraction", "结束。", "船返港。"], "Unexpected speech segments: \(spoken)")
        precondition(languages == ["zh-Hans", "en", "fr", "en", "zh-Hans", "en", "fr", "zh-Hans",
                                   "zh-Hans", "en", "zh-Hans", "zh-Hant"], "Unexpected language order: \(languages)")
        precondition(loads == [1, 2, 3, 4] && cursor.section == 3)

        let insideEnglish = SpeechReadingStream.Position(section: 0, offset: source.range(of: "operate").location)
        let selection = ReaderEPUBSpeech(start: insideEnglish, end: target, publication: publication,
                                         currentChapter: first) { try publication.chapter(at: $0) }
        cursor = insideEnglish
        let initial = try await selection.segment(after: cursor)!
        precondition(initial.text == "operate" && initial.language == "en" && initial.start == insideEnglish)
        while let segment = try await selection.segment(after: cursor) {
            precondition(segment.end <= target)
            if segment.end == target { precondition(segment.text == "船返" && segment.language == "zh-Hant") }
            cursor = segment.end
        }
        precondition(cursor == target)

        loads.removeAll()
        let chapterBoundary = SpeechReadingStream.Position(section: 3, offset: 0)
        let beforeLast = ReaderEPUBSpeech(start: start, end: chapterBoundary, publication: publication,
                                          currentChapter: first) { index in
            loads.append(index)
            return try publication.chapter(at: index)
        }
        let afterFirst = SpeechReadingStream.Position(section: 0, offset: first.text.length)
        let noMoreText = try await beforeLast.segment(after: afterFirst)
        precondition(noMoreText == nil && loads == [1, 2])
        if let traditional = SpeechReadingVoice.resolve("zh-TW", available: []) {
            let voice = SpeechReadingVoice.resolve("zh-Hant", available: [])
            precondition(voice?.language == traditional.language)
        }
        print("Native ebook speech switched inline languages, kept graphemes and source limits, and skipped empty chapters")
    }

    @MainActor
    private static func checkSharedChapterReads(_ chapter: ReaderEPUBChapter) async throws {
        typealias ChapterResult = Result<ReaderEPUBChapter, any Error>
        enum ReadError: Error { case unavailable }

        @MainActor final class Source {
            var next = 0
            var requested: [Int: CheckedContinuation<ReaderEPUBChapter, any Error>] = [:]
            var cancelled: [Int: Bool] = [:]

            func read(_ section: Int) async throws -> ReaderEPUBChapter {
                let id = next
                next += 1
                defer { cancelled[id] = Task.isCancelled }
                return try await withCheckedThrowingContinuation { requested[id] = $0 }
            }

            func deliver(_ result: ChapterResult, to id: Int) {
                requested.removeValue(forKey: id)!.resume(with: result)
            }
        }

        let section = chapter.spineIndex
        let source = Source()
        var replies: [Int: ChapterResult] = [:]
        func request(_ loader: ReaderEPUBChapterLoader, _ id: Int) -> Task<Void, Never> {
            Task { @MainActor in
                do { replies[id] = .success(try await loader.chapter(at: section)) }
                catch { replies[id] = .failure(error) }
            }
        }
        func awaitEvent(_ description: String, _ ready: () -> Bool) async throws {
            for _ in 0..<300 {
                if ready() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            preconditionFailure("Timed out waiting for " + description)
        }
        func assertCancelled(_ id: Int) {
            guard case .failure(is CancellationError)? = replies[id] else {
                preconditionFailure("Request \(id) was not cancelled")
            }
        }

        let shared = ReaderEPUBChapterLoader(read: source.read)
        let first = request(shared, 0)
        _ = request(shared, 1)
        try await awaitEvent("both waiters on the same chapter") {
            shared.pendingRead(in: section)?.waiters == 2 && source.requested[0] != nil
        }
        first.cancel()
        first.cancel()
        try await awaitEvent("the cancelled waiter") { replies[0] != nil }
        assertCancelled(0)
        precondition(shared.pendingRead(in: section)?.waiters == 1 && source.next == 1)
        source.deliver(.success(chapter), to: 0)
        try await awaitEvent("the surviving waiter") { replies[1] != nil }
        let cached = try await shared.chapter(at: section)
        let survivor = try replies[1]!.get()
        precondition(survivor.text.string == chapter.text.string && cached.spineIndex == section)
        precondition(source.next == 1 && source.cancelled[0] == false && shared.finishedReads == 1)
        shared.close()
        do {
            _ = try await shared.chapter(at: section)
            preconditionFailure("A cached chapter survived closing its revision")
        } catch is CancellationError {}

        let oldResults: [ChapterResult] = [.success(chapter), .failure(ReadError.unavailable), .failure(CancellationError())]
        let deliveryOrders = oldResults.flatMap { [($0, true), ($0, false)] }
        for (round, delivery) in deliveryOrders.enumerated() {
            let (result, oldFirst) = delivery
            let loader = ReaderEPUBChapterLoader(read: source.read)
            let oldRead = source.next, oldWaiter = 2 + 2 * round
            let abandoned = request(loader, oldWaiter)
            try await awaitEvent("the old chapter load") { source.requested[oldRead] != nil }
            let oldID = loader.pendingRead(in: section)!.id
            abandoned.cancel()
            try await awaitEvent("cancelling the last old waiter") { replies[oldWaiter] != nil }
            assertCancelled(oldWaiter)
            precondition(loader.pendingRead(in: section) == nil)

            _ = request(loader, oldWaiter + 1)
            try await awaitEvent("a fresh read for the same chapter") { source.requested[oldRead + 1] != nil }
            let newID = loader.pendingRead(in: section)!.id
            precondition(newID != oldID)
            if oldFirst {
                source.deliver(result, to: oldRead)
                try await awaitEvent("the stale completion reaching the loader") { loader.finishedReads == 1 }
                precondition(loader.pendingRead(in: section)?.id == newID)
                precondition(loader.pendingRead(in: section)?.waiters == 1 && replies[oldWaiter + 1] == nil)
            }

            source.deliver(.success(chapter), to: oldRead + 1)
            try await awaitEvent("the replacement chapter delivered without another read") { replies[oldWaiter + 1] != nil }
            let replacement = try replies[oldWaiter + 1]!.get()
            if !oldFirst {
                source.deliver(result, to: oldRead)
                try await awaitEvent("the stale completion after publication") { loader.finishedReads == 2 }
            }
            let cached = try await loader.chapter(at: section)
            precondition(replacement.text.string == chapter.text.string && source.next == oldRead + 2)
            precondition(cached.text.string == chapter.text.string && loader.pendingRead(in: section) == nil)
            precondition(source.cancelled[oldRead] == true && source.cancelled[oldRead + 1] == false && loader.finishedReads == 2)
            loader.close()
        }

        let closing = ReaderEPUBChapterLoader(read: source.read)
        let closingRead = source.next
        let closingWaiter = 2 + 2 * deliveryOrders.count
        _ = request(closing, closingWaiter)
        try await awaitEvent("a pending read for a closing revision") { source.requested[closingRead] != nil }
        closing.close()
        try await awaitEvent("closing the revision cancels its waiter") { replies[closingWaiter] != nil }
        assertCancelled(closingWaiter)
        source.deliver(.success(chapter), to: closingRead)
        try await awaitEvent("the closed revision receives a late result") { closing.finishedReads == 1 }
        precondition(closing.pendingRead(in: section) == nil && source.cancelled[closingRead] == true)
        print("Native chapter loading shared one read, preserved the surviving waiter, and ignored old success, failure and cancellation after replacement")
    }

    @MainActor
    private static func checkNarrationViewport(file: URL, root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Narration Viewport Library"))
        let book = try await library.importBook(from: file)
        let session = ReaderEPUBSession(library: library, readingLease: nil)
        let initialSize = CGSize(width: 420, height: 360)
        var positions = 0
        session.setViewport(initialSize)
        await session.open(file: file, book: book, edition: nil, initialPosition: nil,
                           appearance: .init(flow: .scrolled, columns: .single),
                           location: { _, _, reading in if reading { positions += 1 } }, restored: nil, external: { _ in })
        defer { session.stop() }
        session.setContinuousScrollActive(true)
        for _ in 0..<200 where !session.continuousLayouts.contains(where: { $0.chapter.spineIndex == 1 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let first = session.layout, let second = session.continuousLayouts.first(where: { $0.chapter.spineIndex == 1 }) else {
            preconditionFailure("Both chapters must be mounted before measuring narration")
        }
        let anchor = (second.chapter.text.string as NSString).range(of: "岸")
        let char = second.selectionRects(for: anchor.location..<NSMaxRange(anchor), onPage: 0).first!
        let clipped = char.insetBy(dx: char.width * 0.22, dy: char.height * 0.22)
        let visible = ReaderEPUBSession.NarrationPage(layout: second, index: 0, visible: clipped, tableOffset: nil)
        let margin = ReaderEPUBSession.NarrationPage(layout: first, index: 0,
                                                    visible: CGRect(x: 0, y: 0, width: 2, height: 2), tableOffset: nil)
        let presentation = session.presentation
        var streams: [SpeechReadingStream] = []
        SpeechSynthesizer.shared.onRead = { stream, owner in
            precondition(owner == session.speechID)
            streams.append(stream)
        }
        defer { SpeechSynthesizer.shared.onRead = nil }

        // Keep the old chapter active while the visible portion has reached the following chapter.
        session.showNarrationViewport([visible, margin], for: presentation)
        session.readAloud()
        precondition(streams.count == 1 && session.layout === first && positions == 0)
        let stream = streams[0]
        precondition(stream.position == .init(section: 1, offset: anchor.location))
        let narration = try await stream.load(stream.position)
        precondition(narration?.text == "岸。")

        session.setViewport(CGSize(width: 400, height: 380))
        precondition(session.presentation != presentation)
        session.showNarrationViewport([visible], for: presentation)
        session.readAloud()
        precondition(streams.count == 1 && session.speechError != nil && positions == 0)
        print("Native ebook narration used the first visible grapheme during a chapter crossing and rejected the old viewport")
    }

    @MainActor
    private static func checkMarkdownPreviewReading() async throws {
        let markdown = "# 读书会\r\n\r\n🚄甲说：Caf**e\u{0301}**[进站](https://example.org/hidden)。\r\n\r\n"
            + "我们**乘坐**火\r\n车，又看见火车进站。\r\n\r\n明天继续旅行。\r\n\r\n"
            + "Re-read **the**  \r\nbook.\r\n\r\nRead it again.\r\n\r\n"
            + "```swift\r\nlet x = 1\r\nprint(x)\r\n```\r\n\r\nAfter code."
        let document = ReaderMarkdownDocument(markdown)
        let visible = document.text as NSString
        precondition(document.source.utf8.elementsEqual(markdown.utf8))
        precondition(!document.text.contains("example.org") && !document.text.contains("**")
                     && !document.text.contains("```") && visible.hasPrefix("读书会\n🚄甲说：Cafe\u{0301}进站。"))
        let chinese = visible.range(of: "乘").location..<NSMaxRange(visible.range(of: "明天继续"))
        precondition(document.translation(in: NSRange(chinese)) == "乘坐火车，又看见火车进站。\n明天继续")
        let english = visible.range(of: "Re-read").location..<NSMaxRange(visible.range(of: "Read it again."))
        precondition(document.translation(in: NSRange(english)) == "Re-read the book.\nRead it again.")
        let code = visible.range(of: "let x = 1\r\nprint(x)")
        precondition(code.location != NSNotFound && document.translation(in: code) == "let x = 1\nprint(x)")
        let codeAndNext = NSRange(code.location..<NSMaxRange(visible.range(of: "After code.")))
        precondition(document.translation(in: codeAndNext) == "let x = 1\nprint(x)\nAfter code.")

        let accent = visible.range(of: "e\u{0301}")
        let throughLink = accent.location..<NSMaxRange(visible.range(of: "进"))
        let sourceRanges = document.sourceRanges(in: NSRange(throughLink))!
        let source = markdown as NSString
        precondition(sourceRanges.map { source.substring(with: NSRange($0)) } == ["e\u{0301}", "进"])
        precondition(document.characterStart(at: accent.location + 1) == accent.location)
        let emoji = visible.range(of: "🚄")
        let mappedEmoji = document.sourceRanges(in: NSRange(location: emoji.location + 1, length: 1))!
        precondition(mappedEmoji.map { source.substring(with: NSRange($0)) } == ["🚄"])

        let selected = document.narration(from: throughLink.lowerBound, to: throughLink.upperBound)
        let spoken = try await selected.load(selected.position)!
        precondition(spoken.text.utf8.elementsEqual("e\u{0301}进".utf8) && spoken.end.offset == throughLink.upperBound)
        let exhausted = try await selected.load(spoken.end)
        precondition(exhausted == nil)
        let continuation = document.narration(from: accent.location)
        let first = try await continuation.load(continuation.position)!
        let next = try await continuation.load(first.end)!
        precondition(first.text.utf8.elementsEqual("e\u{0301}进站。".utf8) && next.text == "我们乘坐火车，又看见火车进站。")
        try await checkNoteNarrationViewport()
        try await checkMarkdownMath()
        checkMarkdownBlockEditing()
        checkMarkdownMermaidProjection()
        checkMarkdownEmptyCodeFences()
        try checkMarkdownNoteLinks()
        checkMarkdownProseEditing()
        checkMarkdownModeTransfer()
        checkNoteSourceReturn()
        checkNotePassageLayoutDelivery()
        checkMarkdownTableEditing()
        checkMarkdownSourceSyntax()
        await checkMarkdownFencedCodeSyntax()
        checkMarkdownTasks()
        checkMarkdownFormatting()
        try checkAIAnswerSource()
        checkAIQuestionBoundaries()
        checkAIAnswerCitations()
        try checkAINoteProvenance()
        try await checkAIBookSummary()
        await checkAIAnswerTitleDraft()
        print("Markdown preview preserved source positions and selected ranges for translation and cross-paragraph narration")
    }

    @MainActor
    private static func checkNoteNarrationViewport() async throws {
        let document = ReaderMarkdownDocument("已读完。\n\n---\n\n靠岸。\n\n🚄下一段。")
        let text = document.text as NSString
        let storage = NSTextStorage(string: document.text, attributes: [.font: NSFont.systemFont(ofSize: 24)])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 250, height: 300))
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)

        func box(for range: NSRange) -> CGRect {
            layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
        }
        func visible(in rect: CGRect) -> Int? {
            layout.firstVisibleNoteCharacter(in: rect, container: container, accepts: document.isReadableNarrationCharacter)
        }

        let firstWord = text.range(of: "靠岸")
        let hit = text.range(of: "岸")
        let glyph = box(for: hit)
        let clipped = glyph.insetBy(dx: glyph.width / 4, dy: glyph.height / 4)
        precondition(visible(in: clipped) == hit.location)
        precondition(visible(in: clipped.offsetBy(dx: 200, dy: 0)) == nil)
        let rule = document.blocks.first { $0.kind == .thematicBreak }!
        let afterRule = box(for: NSRange(rule.range)).union(box(for: firstWord))
        precondition(visible(in: afterRule) == firstWord.location)

        let emoji = text.range(of: "🚄")
        let emojiBox = box(for: emoji)
        precondition(visible(in: emojiBox.insetBy(dx: emojiBox.width / 4, dy: emojiBox.height / 4)) == emoji.location)

        let word = document.narrationWord(at: hit.location)!
        precondition(word == firstWord)
        let gesture = ReaderNoteNarrationPress(character: hit.location, word: word, previousSelection: NSRange(location: 0, length: 0))!
        let selection = document.validRange(word)!
        precondition(gesture.start(in: selection) == hit.location)
        precondition(gesture.start(in: selection.lowerBound..<(selection.upperBound + 1)) == nil)
        precondition(ReaderNoteNarrationPress(character: hit.location, word: word, previousSelection: word) == nil)

        let fromViewport = document.narration(from: visible(in: clipped)!)
        let fromPress = document.narration(from: gesture.start(in: selection)!)
        let selectionOnly = document.narration(from: selection.lowerBound, to: selection.upperBound)
        let viewportText = try await fromViewport.load(fromViewport.position)
        let pressText = try await fromPress.load(fromPress.position)
        let selectedText = try await selectionOnly.load(selectionOnly.position)
        precondition(viewportText?.text == "岸。" && pressText?.text == "岸。" && selectedText?.text == "靠岸")
        print("Markdown narration used clipped viewport glyphs, retained complete graphemes, and distinguished the pressed character from the selected word")
    }

    private static func checkMarkdownSourceSyntax() {
        let source = [
            "# 中文 **标题**", "- [ ] [link](https://example.com)", "| A | B |",
            "正文 $E=mc^2$", #"`$literal$` 与 \(x^2\)"#, "~~~swift", #"  let price = "$x$""#, "~~~",
            "```mermaid", "flowchart TD", "A --> B", "```", "# 结束", ""
        ].joined(separator: "\r\n")
        let bytes = Data(source.utf8)
        let text = source as NSString
        let spans = ReaderMarkdownSyntax.spans(in: source)
        func tokens(_ kind: ReaderMarkdownSyntax.Kind) -> [String] {
            spans.filter { $0.kind == kind }.map { text.substring(with: $0.range) }
        }
        precondition(tokens(.heading) == ["# 中文 **标题**", "# 结束"])
        precondition(tokens(.emphasis) == ["**", "**"])
        precondition(tokens(.marker).contains("- [ ]") && tokens(.marker).filter { $0 == "|" }.count == 3)
        precondition(tokens(.link) == ["[link](https://example.com)"])
        precondition(tokens(.formula) == ["$E=mc^2$", #"\(x^2\)"#])
        precondition(tokens(.code) == ["`$literal$`"])
        precondition(tokens(.fencedCode) == [#"  let price = "$x$""#, "flowchart TD", "A --> B"])
        precondition(spans.allSatisfy { Range($0.range, in: source) != nil } && Data(source.utf8) == bytes)
        print("Markdown source highlighting preserved UTF-8, CRLF, and code and math boundaries")
    }

    private static func checkMarkdownFencedCodeSyntax() async {
        let swift = "\tlet title = \"中文🙂 <>&\"\r\n  let gain = 71\r\n"
        let python = "# explanation\r\ndef add(a):\r\n    return a + 71\r\n"
        let unknown = "  let unknown = 91\r\n"
        let unfinished = "let tail = 8"
        let note = "前文。\r\n\r\n```SwIfT linenos\r\n" + swift + "```\r\n\r\n> ~~~py\r\n"
            + "> # explanation\r\n> def add(a):\r\n>     return a + 71\r\n> ~~~\r\n\r\n"
            + "```qa-unregistered\r\n" + unknown + "```\r\n\r\n```swift\r\n" + unfinished
        let document = ReaderMarkdownDocument(note)
        let blocks = document.blocks.filter { $0.code != nil }
        precondition(blocks.compactMap(\.code?.text) == [swift, python, unknown, unfinished])
        precondition(blocks[0].code?.language == "swift" && blocks[1].code?.language == "py")
        for (block, code) in zip(blocks, [swift, python, unknown, unfinished]) {
            precondition(document.copyWithFormulas(in: NSRange(block.range))?.utf8.elementsEqual(code.utf8) == true)
        }

        let snippets = blocks.compactMap(\.code?.snippet)
        let highlighter = ReaderCodeHighlighter.shared
        let previewColors = await highlighter.colors(for: snippets)
        let swiftTokenText = previewColors[snippets[0], default: []].map { (swift as NSString).substring(with: NSRange($0.range)) }
        precondition(swiftTokenText == ["let", "\"中文🙂 <>&\"", "let", "71"], "\(swiftTokenText)")
        precondition(previewColors[snippets[2]]?.isEmpty == true)
        let rawColors = await highlighter.colors(inMarkdown: note)
        let raw = note as NSString
        let colored = rawColors.tokens.map { (raw.substring(with: NSRange($0.range)), $0.kind) }
        precondition(colored.contains { $0 == ("# explanation", .comment) })
        precondition(colored.contains { $0 == ("def", .keyword) } && colored.contains { $0 == ("return", .keyword) })
        precondition(colored.filter { $0 == ("71", .number) }.count == 2)
        precondition(!colored.contains { $0.0.contains("unknown") || $0.0 == "91" || $0.0.contains("~~~") })
        precondition(rawColors.codeRanges.contains { raw.substring(with: NSRange($0)) == "    return a + 71\r\n" })
        precondition(document.source.utf8.elementsEqual(note.utf8))

        let extra = [
            ReaderCodeSnippet(language: "rust", source: Data("fn run() { let token = 11; }".utf8)),
            ReaderCodeSnippet(language: "typescript", source: Data("const x: number = 12".utf8)),
            ReaderCodeSnippet(language: "cpp", source: Data("int x = 13;".utf8)),
            ReaderCodeSnippet(language: "json", source: Data(#"{"count": 14}"#.utf8)),
        ]
        let extraColors = await highlighter.colors(for: extra)
        precondition(extra.allSatisfy { extraColors[$0]?.contains { $0.kind == .number } == true })
        print("Offline fenced code colors use language grammars and preserve Unicode, indentation, CRLF, and unfinished code")
    }

    private static func checkMarkdownModeTransfer() {
        let source = "# 首段\r\n\r\n同文 🙂\r\n\r\n```mermaid\r\nflowchart LR\r\nA --> B\r\n```\r\n\r\n"
            + "# **同文 🙂**\r\n\r\n> ```swift\r\n>     let name = \"杭州🙂\"\r\n>     print(name)\r\n> ```\r\n\r\n"
            + "尾段 $E=mc^2$。\r\n"
        let raw = source as NSString
        let fallback = ReaderMarkdownDocument(source, renderedMermaid: [])
        let diagram = fallback.blocks.compactMap(\.mermaid).first!
        let rendered = ReaderMarkdownDocument(source, renderedMermaid: [diagram.source])
        let before = fallback.text as NSString
        let after = rendered.text as NSString

        let heading = raw.range(of: "# **同文")
        let sameTitle = after.range(of: "同文 🙂", options: .backwards)
        precondition(rendered.displayViewportOffset(at: heading.location) == sameTitle.location)
        let oldVisible = before.range(of: "同文 🙂", options: .backwards)
        let captured = fallback.sourceViewportOffset(at: oldVisible.location)
        precondition(captured == raw.range(of: "同文 🙂", options: .backwards).location)
        precondition(rendered.displayViewportOffset(at: captured) == sameTitle.location)

        let selected = after.range(of: "杭州🙂")
        let selectedSource = raw.range(of: "杭州🙂")
        precondition(rendered.sourceSelectionForModeSwitch(selected) == selectedSource)
        precondition(rendered.displaySelectionForModeSwitch(selectedSource) == selected)
        let codeLine = after.range(of: "print(name)")
        precondition(rendered.sourceViewportOffset(at: codeLine.location) == raw.range(of: "print(name)").location)
        let code = rendered.blocks.first { $0.code?.language == "swift" }!
        let rawCode = rendered.sourceSelectionForModeSwitch(NSRange(code.range))!
        precondition(raw.substring(with: rawCode).hasSuffix("    print(name)\r\n"))
        precondition(rendered.displaySelectionForModeSwitch(rawCode) == NSRange(code.range))

        let formula = raw.range(of: "$E=mc^2$")
        let formulaDisplay = rendered.displaySelectionForModeSwitch(formula)!
        precondition(after.substring(with: formulaDisplay) == "\u{FFFC}")
        precondition(rendered.sourceSelectionForModeSwitch(formulaDisplay) == formula)
        precondition(rendered.source.utf8.elementsEqual(source.utf8))
        print("Markdown mode transfer retained duplicate-heading, reflow, code, and formula anchors in the unchanged source")
    }

    private static func checkNoteSourceReturn() {
        let start = "# 海岸笔记\r\n\r\n第一处 同文 🙂。\r\n\r\n"
        let citedLine = "🧭 第二处 同文 🙂。\r\n"
        let source = start + citedLine + "\r\n末段。"
        let selected = (source as NSString).range(of: "同文 🙂", options: .backwards)
        let caret = NSRange(location: NSMaxRange(selected), length: 0)
        let note = ReaderNoteReturnPosition(noteID: UUID(), preview: true, source: source, selection: [selected, caret],
                                            anchor: .init(offset: start.utf16.count, lineFraction: 0.375))

        let same = note.restore(in: source)
        precondition(same.selection == [selected, caret])
        precondition(same.viewport?.anchor.offset == start.utf16.count && same.viewport?.anchor.lineFraction == 0.375)
        precondition(same.viewport?.source == Data(source.utf8))

        let prefix = "同步插入 🌊\r\n\r\n"
        let changed = prefix + source
        let moved = note.restore(in: changed)
        let movedRange = (changed as NSString).range(of: "同文 🙂", options: .backwards)
        precondition(moved.selection == [movedRange, NSRange(location: NSMaxRange(movedRange), length: 0)])
        precondition(moved.viewport?.anchor.offset == start.utf16.count + prefix.utf16.count)
        precondition(moved.viewport?.anchor.lineFraction == 0.375 && moved.viewport?.source == Data(changed.utf8))

        let replaced = note.restore(in: source.replacingOccurrences(of: citedLine, with: "删去了旧引文。\r\n"))
        precondition(replaced.selection.isEmpty && replaced.viewport == nil)

        let closing = ReaderNoteReturnPosition(noteID: note.noteID, preview: true, source: changed,
                                               selection: [movedRange], anchor: nil)
        let retained = closing.preservingAnchor(from: note)
        precondition(retained.source.utf8.elementsEqual(changed.utf8) && retained.selection == [movedRange])
        precondition(retained.anchor?.offset == start.utf16.count + prefix.utf16.count)
        precondition(retained.anchor?.lineFraction == 0.375)

        let sourceMode = ReaderNoteReturnPosition(noteID: note.noteID, preview: false, source: changed,
                                                  selection: [movedRange], anchor: nil)
        let unrelated = ReaderNoteReturnPosition(noteID: UUID(), preview: true, source: changed,
                                                 selection: [movedRange], anchor: nil)
        precondition(sourceMode.preservingAnchor(from: note).anchor == nil)
        precondition(unrelated.preservingAnchor(from: note).anchor == nil)
        print("Returning to a note retained the source caret and viewport and rejected a replaced line")
    }

    @MainActor
    private static func checkNotePassageLayoutDelivery() {
        var callbacks: [@MainActor () -> Void] = []
        let viewport = ReaderNoteViewport { callbacks.append($0) }
        let original = Data("旧例：周五交稿。\n\n📌结论：周五交稿。".utf8)
        let current = Data("现版：请于周五交稿。".utf8)
        let previous = ReaderNoteViewport.Restoration(source: original, anchor: .init(offset: 17, lineFraction: 0))
        let direct = ReaderNoteViewport.Restoration(source: current, anchor: .init(offset: 5, lineFraction: 0))
        let reopened = ReaderNoteViewport.Restoration(source: original, anchor: previous.anchor)
        var applied: [Int] = []
        var layoutReady = false
        func apply(_ anchor: ReaderNoteViewport.Anchor) -> Bool {
            applied.append(anchor.offset)
            return true
        }

        viewport.restore(previous, source: original, using: apply)
        viewport.restore(direct, source: current, using: apply)
        viewport.restore(reopened, source: original) { anchor in
            guard layoutReady else { return false }
            return apply(anchor)
        }
        precondition(callbacks.count == 3)
        callbacks[1]()
        callbacks[0]()
        callbacks[2]()
        precondition(applied.isEmpty && !viewport.didRestore(reopened))

        layoutReady = true
        viewport.layoutChanged()
        viewport.layoutChanged()
        precondition(callbacks.count == 4)
        callbacks[3]()
        callbacks[0]()
        callbacks[2]()
        precondition(applied == [17] && viewport.didRestore(reopened))

        let returning = ReaderNoteViewport.Restoration(source: original, anchor: previous.anchor)
        viewport.restore(returning, source: original, using: apply)
        viewport.cancelPending()
        viewport.restore(returning, source: original, using: apply)
        callbacks[4]()
        precondition(applied == [17] && !viewport.didRestore(returning))
        callbacks[5]()
        precondition(applied == [17, 17] && viewport.didRestore(returning))
        print("Note passage positioning waited for layout, ignored old accesses, and applied the current request once")
    }

    private static func checkMarkdownNoteLinks() throws {
        func note(_ title: String, _ source: String, notebook: UUID = ReaderNotebook.defaultID,
                  privateNote: Bool = false) throws -> ReaderPersonalNote {
            let id = UUID()
            let revision = try ReaderNoteRevision(noteID: id, parents: [], title: title, source: Data(source.utf8),
                                                  privateNote: privateNote)
            return ReaderPersonalNote(id: id, versions: [revision], notebookID: notebook)
        }
        let notebook = ReaderNotebook(id: UUID(), name: "港口", redirect: nil, revision: .init(sequence: 1, id: UUID()))
        let target = try note("日报", "# 同名 **标题**\r\n\r\n甲\r\n\r\n# 同名 **标题**\r\n\r\n正文 🐚 ^coast",
                              notebook: notebook.id)
        let other = try note("日报", "另一个笔记。")
        let secret = try note("日报", "私密正文。", privateNote: true)
        guard let blockID = target.current.blocks.last?.id else { throw ReaderNoteError.unavailable }
        let references = ["[[日报]]", "[[港口/日报.md#同名 标题]]", "[[港口/日报^coast]]", "[[港口/日报#^\(blockID.uuidString)]]",
                          "[[\(target.id.uuidString).md]]", "[[#本页]]"]
        let raw = "# 本页\r\n\r\n📝 " + references.joined(separator: "、")
            + "\r\n\r\n" + #"\[[已转义]] 和 ![[嵌入]]、`[[行内代码]]`。"#
            + " [[有效]]。\r\n\r\n~~~text\r\n[[围栏内]]\r\n~~~\r\n\r\n$[[公式]]$"
        let origin = try note("起点", raw)
        let parser = ReaderMarkdownDocument(raw)
        let parsed = ReaderNoteWikiLink.matches(in: parser)
        let source = raw as NSString
        precondition(parsed.map { source.substring(with: $0.source) } == references + ["[[有效]]"])
        precondition(parsed.allSatisfy { (parser.text as NSString).substring(with: $0.display) == source.substring(with: $0.source) })
        let revealed = parser.revealingProse(at: parsed[0].source.location)
        precondition(!ReaderNoteWikiLink.matches(in: revealed).contains { $0.source == parsed[0].source })
        precondition(parser.source.utf8.elementsEqual(raw.utf8))

        let notes = [origin, other, target, secret]
        func matches(_ index: Int) -> [ReaderNoteWikiLink.Destination] {
            parsed[index].target.destinations(from: origin, notes: notes, notebooks: [notebook])
        }
        precondition(matches(0).map(\.noteID) == [other.id, target.id])
        precondition(matches(0).allSatisfy { $0.id.sourceBytes == nil })
        let headings = matches(1)
        precondition(headings.map(\.noteID) == [target.id, target.id] && headings.compactMap(\.line) == [1, 5])
        precondition(Set(headings.map(\.id)).count == 2)
        precondition(headings.compactMap { $0.id.sourceBytes }.map { String(decoding: target.current.source[$0], as: UTF8.self) }
                     == ["同名 **标题", "同名 **标题"])
        let authored = matches(2).first?.id.sourceBytes
        precondition(authored.map { String(decoding: target.current.source[$0], as: UTF8.self) } == "正文 🐚 ^coast")
        precondition(matches(3).first?.id.sourceBytes == authored)
        precondition(matches(4).map(\.noteID) == [target.id] && matches(5).map(\.noteID) == [origin.id])
        precondition(matches(6).isEmpty)
        precondition(parsed[0].target.destinations(from: secret, notes: notes, notebooks: [notebook]).map(\.noteID) == [secret.id])
        print("Wiki links retained exact Unicode source ranges, disambiguated notes and headings, and stayed within the source note's privacy scope")
    }

    private static func checkMarkdownEmptyCodeFences() {
        let swift = "```swift\r\n```"
        let untyped = "~~~\r\n~~~~"
        let whitespace = "````rust\r\n  \r\n````"
        let quoted = "~~~python\r\n> ~~~"
        let listed = "```go\r\n  ```"
        let unfinished = "```unknown"
        let nestedExample = "````markdown\r\n```swift\r\n```\r\n````"
        let html = "<!--\r\n~~~sh\r\n~~~\r\n-->"
        let leading = ["开头 🙂"]
        let following = [untyped, whitespace, "> " + quoted, "- " + listed, nestedExample, html, "末尾 **文本**。", unfinished]
        let source = (leading + [swift] + following).joined(separator: "\r\n\r\n")

        let preview = ReaderMarkdownDocument(source, renderedMermaid: [])
        let edits = preview.blocks.compactMap { preview.editableBlock(at: $0.range.lowerBound) }
        precondition(edits.map(\.kind) == Array(repeating: .code, count: 7))
        precondition(edits.compactMap { $0.text(in: source) }
                     == [swift, untyped, whitespace, quoted, listed, nestedExample, unfinished])
        precondition(preview.text.hasPrefix("开头 🙂\n" + swift) && preview.text.hasSuffix("末尾 文本。\n" + unfinished))
        precondition(preview.source.utf8.elementsEqual(source.utf8))

        let filled = "```swift\r\n    let value = \"杭州🙂\"\r\n```"
        let changed = edits[0].replacing(in: source, expecting: source, with: filled)!
        precondition(changed.utf8.elementsEqual((leading + [filled] + following).joined(separator: "\r\n\r\n").utf8))
        let filledPreview = ReaderMarkdownDocument(changed, renderedMermaid: [])
        let code = filledPreview.blocks.compactMap(\.code).first!
        precondition(code.language == "swift" && code.text == "    let value = \"杭州🙂\"\r\n")
        precondition(!filledPreview.text.contains(filled))
        let readOnly = ReaderMarkdownDocument(swift)
        precondition(readOnly.text.isEmpty)
        print("Empty ordinary code fences stayed visible, editable, and byte-exact until filled")
    }

    private static func checkMarkdownProseEditing() {
        let raw = "# Title\r\n\r\n前文 **bold** 后文\r\n\r\n$E=mc^2$\r\n\r\n```swift\r\n    let value = 1\r\n```"
        let parsed = ReaderMarkdownDocument(raw)
        let bold = (parsed.text as NSString).range(of: "bold")
        let edit = parsed.editingProse(in: bold, replacement: "粗体")!
        precondition(edit.markdown.utf8.elementsEqual(raw.replacingOccurrences(of: "bold", with: "粗体").utf8))
        let active = ReaderMarkdownDocument(edit.markdown).revealingProse(at: edit.caret)
        precondition(active.text.contains("前文 **粗体** 后文"))
        precondition(active.text.hasPrefix("Title\n"))
        precondition(active.hasRenderedMath)
        let native = active.displayCaret(for: edit.caret)!
        precondition(active.sourceSelection(for: NSRange(location: native, length: 0))?.location == edit.caret)
        let punctuation = active.editingProse(in: NSRange(location: native, length: 0), replacement: "🙂")!
        precondition(punctuation.markdown.contains("**粗体🙂**"))
        let atom = (active.text as NSString).range(of: "\u{FFFC}")
        precondition(active.editingProse(in: atom, replacement: "overwritten") == nil)
        let fenced = (active.text as NSString).range(of: "let value")
        precondition(active.editingProse(in: fenced, replacement: "let changed") == nil)

        var document = ReaderMarkdownDocument("")
        var caret = 0
        for character in ["#", " ", "标", "题", " ", "\n", "\n", "-", " ", "要", "点"] {
            let rendered = document.displayCaret(for: caret)!
            let edit = document.editingProse(in: NSRange(location: rendered, length: 0), replacement: character)!
            caret = edit.caret
            document = ReaderMarkdownDocument(edit.markdown).revealingProse(at: caret)
            precondition(document.displayCaret(for: caret) != nil)
        }
        precondition(document.source == "# 标题 \n\n- 要点")
        precondition(document.text == "标题\n- 要点")
        let joined = ReaderMarkdownDocument("甲\r\n\r\n乙").editingProse(in: NSRange(location: 1, length: 1), replacement: "")!
        precondition(joined.markdown == "甲乙")
        let newLine = ReaderMarkdownDocument("甲\r\n\r\n乙").editingProse(in: NSRange(location: 0, length: 0), replacement: "丙\n")!
        precondition(newLine.markdown.utf8.elementsEqual("丙\r\n甲\r\n\r\n乙".utf8))
        print("Live Markdown prose edits preserved inline syntax, CRLF, CJK, caret positions, formulas and fenced blocks")
    }

    private static func checkMarkdownTableEditing() {
        let original = [
            "开始", "", "| **名称** | 数字 | 字面值 |", "| :--- | ---: | :---: |",
            #"| 甲\|乙 | | 三 | ignored |"#, "| 少一格 |", "| | | |", "", "尾声"
        ].joined(separator: "\r\n")
        func model(_ source: String) -> (ReaderMarkdownDocument, ReaderMarkdownTable) {
            let document = ReaderMarkdownDocument(source, inlineTables: true)
            let tables = document.blocks.compactMap(\.table)
            precondition(tables.count == 1, source)
            return (document, tables[0])
        }
        let (document, table) = model(original)
        precondition(table.columns == 3 && table.rows.count == 4)
        precondition(table.alignments == [.left, .right, .center])
        precondition(table.cellSource(row: 0, column: 0, in: original) == "**名称**")
        precondition(table.cellSource(row: 1, column: 0, in: original) == #"甲\|乙"#)
        precondition(String(ReaderMarkdownTable.displayCell(#"`a\|b`"#).characters) == "a|b")
        precondition(document.text == "开始\n\u{FFFC}\n尾声")
        precondition(document.copyWithFormulas(in: NSRange(location: 3, length: 1))?.contains("甲|乙\t\t三") == true)
        let reveal = document.revealingProse(at: 0)
        precondition(reveal.blocks.compactMap(\.table) == [table])

        let changed = table.changed(.cell(row: 1, column: 1, value: "9|10"), in: original)!
        let expected = original.replacingOccurrences(of: #"| 甲\|乙 | | 三"#, with: #"| 甲\|乙 |9\|10 | 三"#)
        precondition(changed.utf8.elementsEqual(expected.utf8))
        let (_, edited) = model(changed)
        let missing = edited.changed(.cell(row: 2, column: 2, value: "补齐"), in: changed)!
        let (_, widened) = model(missing)
        precondition(widened.rows.count == 4 && widened.cellSource(row: 2, column: 1, in: missing).isEmpty)
        precondition(widened.cellSource(row: 2, column: 2, in: missing) == "补齐")
        let added = widened.changed(.insertColumn(after: 1), in: missing)!
        let (_, four) = model(added)
        precondition(four.columns == 4 && four.cellSource(row: 1, column: 3, in: added) == "三")
        precondition(added.contains("ignored") && added.hasSuffix("\r\n\r\n尾声"))
        let removed = four.changed(.removeColumn(2), in: added)!
        let (_, three) = model(removed)
        precondition(three.columns == 3 && three.cellSource(row: 1, column: 2, in: removed) == "三")
        let rowAdded = three.changed(.insertRow(after: 0), in: removed)!
        let (_, withNewRow) = model(rowAdded)
        precondition(withNewRow.rows.count == 5)
        precondition(withNewRow.cellSource(row: 1, column: 0, in: rowAdded).isEmpty)
        let undoNewRow = withNewRow.changed(.removeRow(1), in: rowAdded)!
        precondition(undoNewRow.utf8.elementsEqual(removed.utf8))
        let empty = "before\n\n| | |\n| --- | --- |\n| | |\n\nafter"
        let (emptyDocument, emptyTable) = model(empty)
        precondition(emptyDocument.text == "before\n\u{FFFC}\nafter")
        precondition(emptyTable.rows.count == 2)
        precondition(ReaderMarkdownDocument("```\n| | |\n| --- | --- |\n```", inlineTables: true)
            .blocks.compactMap(\.table).isEmpty)
        print("Markdown table editing preserved source offsets, escaped pipes, ragged rows, and adjacent CRLF prose")
    }

    private static func checkMarkdownBlockEditing() {
        let source = [
            "前文 🙂 \\(a+b\\)。", "", "$$", "\\frac{1}{2}", "$$", "",
            "~~~swift", "    let value = 1", "    print(value)", "~~~", "",
            "```mermaid", "flowchart LR", "  A --> B", "```", "", "后文。",
        ].joined(separator: "\r\n")
        let document = ReaderMarkdownDocument(source)
        let formulas = document.blocks.flatMap(\.runs).filter { $0.formula != nil }
        precondition(formulas.count == 2)
        let inline = document.editableBlock(at: formulas[0].range.lowerBound)!
        precondition(inline.kind == .formula && inline.text(in: source) == "\\(a+b\\)")
        let display = document.editableBlock(at: formulas[1].range.lowerBound)!
        precondition(display.kind == .formula && display.text(in: source) == "$$\r\n\\frac{1}{2}\r\n$$")
        let codeBlocks = document.blocks.filter {
            if case .codeBlock = $0.kind { return true }
            return false
        }
        precondition(codeBlocks.count == 2)
        let code = document.editableBlock(at: codeBlocks[0].range.lowerBound)!
        let codeText = "~~~swift\r\n    let value = 1\r\n    print(value)\r\n~~~"
        precondition(code.kind == .code && code.text(in: source) == codeText)
        let diagram = document.editableBlock(at: codeBlocks[1].range.lowerBound)!
        let diagramText = "```mermaid\r\nflowchart LR\r\n  A --> B\r\n```"
        precondition(diagram.kind == .diagram && diagram.text(in: source) == diagramText)
        precondition(inline.replacing(in: source + "changed", expecting: source, with: "$x$") == nil)
        let updated = code.replacing(in: source, expecting: source, with: codeText.replacingOccurrences(of: "1", with: "2"))
        let expected = source.replacingOccurrences(of: "let value = 1", with: "let value = 2")
        precondition(updated?.utf8.elementsEqual(expected.utf8) == true)
        print("Markdown block edits preserved CRLF, delimiters, adjacent Unicode and code indentation")
    }

    private static func checkMarkdownMermaidProjection() {
        let flow = "```mermaid\r\nflowchart LR\r\n  A[港口] -->|送达| B\r\n```"
        let invalid = "~~~Mermaid\r\nflowchart LR\r\nA[\r\n~~~"
        let unfinished = "````mermaid\r\nsequenceDiagram\r\nA->>B: Hello\r\n```"
        let source = ["前文 🙂", flow, invalid, "后文。", unfinished].joined(separator: "\r\n\r\n")
        let waiting = ReaderMarkdownDocument(source, renderedMermaid: [])
        let requests = waiting.blocks.compactMap(\.mermaid)
        precondition(requests.count == 2)
        precondition(requests.map { $0.edit.text(in: source) } == [flow, invalid])
        precondition(waiting.text.contains("A[港口] -->|送达| B") && waiting.text.contains("A->>B: Hello"))

        let document = ReaderMarkdownDocument(source, renderedMermaid: [requests[0].source])
        let rendered = document.blocks.first { $0.mermaid?.rendered == true }!
        let range = NSRange(rendered.range)
        precondition(document.source.utf8.elementsEqual(source.utf8))
        precondition(document.text.contains("前文 🙂\n\u{FFFC}") && document.text.contains("A[\r\n"))
        precondition(document.editableBlock(at: range.location)?.text(in: source) == flow)
        precondition(document.visibleRange(overlapping: requests[0].edit.sourceRange) == range)
        precondition(document.copyWithFormulas(in: range)?.contains("A[港口] -->|送达| B") == true)
        precondition(document.translation(in: range).contains("港口"))
        let repaired = requests[1].edit.replacing(in: source, expecting: source,
                                                   with: invalid.replacingOccurrences(of: "A[", with: "A --> B"))
        let expected = source.replacingOccurrences(of: invalid, with: invalid.replacingOccurrences(of: "A[", with: "A --> B"))
        precondition(repaired?.utf8.elementsEqual(expected.utf8) == true)
        print("Markdown Mermaid projection preserved fence anchors, fallback source, and adjacent CRLF prose")

        let empty = "~~~Mermaid\r\n~~~~"
        let whiteSpace = "```mermaid\r\n  \r\n```"
        let quoted = "```mermaid\r\n> ```"
        let listed = "```mermaid\r\n  ```"
        let opening = "```mermaid"
        let literal = "````markdown\r\n```mermaid\r\n```\r\n````"
        let html = "<!--\r\n```mermaid\r\n```\r\n-->"
        let draft = ["前文 🙂", empty, whiteSpace, "> " + quoted, "- " + listed, literal, html, "后文。", opening]
            .joined(separator: "\r\n\r\n")
        let draftPreview = ReaderMarkdownDocument(draft, renderedMermaid: [])
        let editable = draftPreview.blocks.compactMap { draftPreview.editableBlock(at: $0.range.lowerBound) }
            .filter { $0.kind == .diagram }
        precondition(editable.compactMap { $0.text(in: draft) } == [empty, whiteSpace, quoted, listed, opening])
        precondition(draftPreview.blocks.compactMap(\.mermaid).isEmpty)
        precondition(draftPreview.text.hasSuffix("后文。\n" + opening))
        let changed = editable.last?.replacing(in: draft, expecting: draft, with: flow)
        precondition(changed?.utf8.elementsEqual((String(draft.dropLast(opening.count)) + flow).utf8) == true)
        precondition(changed.map { ReaderMarkdownDocument($0, renderedMermaid: []).blocks.compactMap(\.mermaid).count } == 1)
        print("Empty Mermaid fences stayed visible and editable across CRLF, quotes, lists, and end-of-note drafts")
    }

    private static func checkMarkdownTasks() {
        let source = "先看 $E=mc^2$。\r\n\r\n- [ ] 重复 👀\r\n  - [X] **重复 👀**\r\n"
            + "  - [x] $x^2$\r\n\r\n> 1. [ ] 引用\r\n> 2. [ ]\r\n\r\n"
            + "- 普通\r\n  [x] 接着写\r\n- \\[x] 转义\r\n- [x]紧接文字\r\n\r\n"
            + "```\r\n- [x] 代码\r\n```"
        let document = ReaderMarkdownDocument(source)
        let tasks = document.blocks.compactMap(\.task)
        precondition(tasks.map(\.isChecked) == [false, true, true, false, false],
                     "Unexpected task states: \(tasks.map(\.isChecked)), rendered: \(document.text)")
        let visible = document.text as NSString
        for task in tasks {
            let box = visible.substring(with: NSRange(location: task.displayOffset, length: 1))
            precondition(box == (task.isChecked ? "☑" : "☐"))
        }
        precondition(document.text.contains("☐  重复 👀") && document.text.contains("☑  重复 👀"))
        precondition(document.text.contains("[x] 接着写") && document.text.contains("[x] 转义"))
        precondition(document.text.contains("[x]紧接文字") && document.text.contains("- [x] 代码"))
        let toggled = tasks[1].toggled(in: source)!
        let expected = source.replacingOccurrences(of: "[X] **重复 👀**", with: "[ ] **重复 👀**")
        precondition(toggled.utf8.elementsEqual(expected.utf8))
        precondition(zip(toggled.utf8, source.utf8).filter { $0 != $1 }.count == 1)
        precondition(tasks[1].toggled(in: toggled) == nil)
        let reparsed = ReaderMarkdownDocument(toggled)
        precondition(reparsed.blocks.compactMap(\.task).map(\.isChecked) == [false, false, true, false, false])
        let selected = visible.range(of: "重复 👀", options: .backwards)
        let original = document.sourceRanges(in: selected)
        precondition(original?.map { (source as NSString).substring(with: NSRange($0)) }.joined() == "重复 👀")
        print("Markdown tasks toggle one UTF-8 byte and preserve repeated, nested and ordered items, formulas and CRLF")
    }

    private static func checkMarkdownFormatting() {
        let source = "甲 👀\r\n  second\r\n\r\nlast"
        let text = source as NSString
        let firstLines = NSRange(location: 0, length: text.range(of: "last").location)
        let bold = ReaderMarkdownFormatting.bold.apply(to: source,
            selections: [text.range(of: "甲 👀"), text.range(of: "second")])!
        precondition(bold.source.utf8.elementsEqual("**甲 👀**\r\n  **second**\r\n\r\nlast".utf8))
        precondition(ReaderMarkdownFormatting.bold.apply(to: bold.source, selections: bold.selections)?
            .source.utf8.elementsEqual(source.utf8) == true)
        let italic = ReaderMarkdownFormatting.italic.apply(to: source, selections: [firstLines])!
        precondition(italic.source.utf8.elementsEqual("*甲 👀*\r\n  *second*\r\n\r\nlast".utf8))

        let checklist = ReaderMarkdownFormatting.checklist.apply(to: source, selections: [firstLines])!
        precondition(checklist.source.utf8.elementsEqual("- [ ] 甲 👀\r\n  - [ ] second\r\n\r\nlast".utf8))
        precondition(ReaderMarkdownFormatting.checklist.apply(to: checklist.source, selections: checklist.selections)?
            .source.utf8.elementsEqual(source.utf8) == true)
        let numbered = ReaderMarkdownFormatting.numbers.apply(to: checklist.source, selections: checklist.selections)!
        precondition(numbered.source.utf8.elementsEqual("1. 甲 👀\r\n  2. second\r\n\r\nlast".utf8))
        let quoted = "> 1. 你好\r\n> 2. 再见"
        let bullets = ReaderMarkdownFormatting.bullets.apply(to: quoted,
            selections: [NSRange(location: 0, length: quoted.utf16.count)])!
        precondition(bullets.source.utf8.elementsEqual("> - 你好\r\n> - 再见".utf8))
        let blank = ReaderMarkdownFormatting.numbers.apply(to: "x\r\n", selections: [NSRange(location: 3, length: 0)])!
        precondition(blank.source == "x\r\n1. " && blank.selections == [NSRange(location: 6, length: 0)])

        let label = "附[录] e\u{0301}"
        let selected = NSRange(location: 0, length: label.utf16.count)
        let url = URL(string: "https://example.org/book_(2)")!
        let link = ReaderMarkdownFormatting.link(url).apply(to: label, selections: [selected])!
        precondition(link.source.utf8.elementsEqual("[附\\[录\\] e\u{0301}](<https://example.org/book_(2)>)".utf8))
        precondition(ReaderMarkdownDocument(link.source).blocks.flatMap(\.runs).first?.link == url)
        precondition(ReaderMarkdownFormatting.link(URL(string: "file:///tmp/sample")!)
            .apply(to: label, selections: [selected]) == nil)
        print("Markdown formatting respects UTF-16 selections, CRLF, list indentation, safe URLs and exact source bytes")
    }

    @MainActor
    private static func checkAIBookSummary() async throws {
        let sample = String(repeating: "👩‍💻", count: 900) as NSString
        let partitions = ReaderAIBookSummary.partitions(in: sample)
        precondition(partitions.count > 2 && partitions.map { sample.substring(with: NSRange($0)) }.joined() == sample as String)
        precondition(partitions.allSatisfy { $0.count <= ReaderAIBookSummary.passageUnits })

        let fingerprint = String(repeating: "e", count: 64)
        let ids = ReaderPDFAnchor.originalPages(count: 5)
        let chapters = (0..<5).map { ReaderAIBookSummary.Unit(label: "Chapter \($0 + 1)", group: $0 < 4 ? 0 : 1) }
        func passage(page: Int, paragraph: Int) -> ReaderAITextPassage {
            let text = "Page \(page + 1) paragraph \(paragraph) says Friday."
            let offsets = ReaderAIPDFPageRanges(pageID: ids[page], ranges: [0..<text.utf16.count])
            let citation = ReaderAICitationTarget(label: chapters[page].label, anchor: .pdf(fingerprint: fingerprint, pages: [offsets]),
                                                  text: text)
            return .init(text: text, citation: citation)
        }
        var states: [ReaderAIBookSummary.Coverage] = [.complete, .partial, .missing, .complete, .complete]
        var changedText = false
        var reads: [Int] = []
        let source = ReaderAIBookSummary.Source(title: "Book fixture", fingerprint: fingerprint, kind: .pages, units: chapters) { page in
            reads.append(page)
            let state = states[page]
            if changedText && page == 0 {
                return .init(coverage: state, passages: [.init(text: "A different readable page")])
            }
            return .init(coverage: state, passages: state == .missing ? [] : (1...2).map { passage(page: page, paragraph: $0) })
        }
        let prepared = try await ReaderAIBookSummary.prepare(source)
        precondition(reads == [0, 1, 2, 3, 4] && prepared.hasText && !prepared.isComplete)
        precondition(prepared.ranges(.complete) == "1, 4–5" && prepared.ranges(.partial) == "2" && prepared.ranges(.missing) == "3")

        do {
            _ = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: false, question: "Summary",
                                                       progress: { _, _ in }, generate: { _, _ in
                preconditionFailure("Dispatched text before approving partial coverage")
            })
            preconditionFailure("Summarized missing pages without opting in")
        } catch ReaderAIBookSummary.Failure.incompleteCoverage {}
        reads.removeAll()
        let expression = try NSRegularExpression(pattern: #"\[\[S[0-9]+\]\]"#)
        var requests: [String] = []
        var updates: [Int] = []
        let result = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: true, question: "Summary",
                                                           progress: { completed, _ in updates.append(completed) }) { input, _ in
            let message = input[1].content
            requests.append(message)
            let text = message as NSString
            let markers = expression.matches(in: message, range: NSRange(location: 0, length: text.length)).map {
                text.substring(with: $0.range)
            }
            return "The passage concerns Friday \(markers.last!)."
        }
        precondition(reads == [0, 1, 3, 4] && updates == [1, 2, 3, 4, 5])
        precondition(requests.count == 5 && requests.filter { $0.contains("paragraph 1 says") }.count == 3)
        precondition(result.answer.markdown.contains("1, 4–5") && result.answer.markdown.contains("[[S8]]"))
        let latest = result.citations.verifiedReferences
        precondition(latest.map(\.number) == [8] && latest.first?.target == passage(page: 4, paragraph: 2).citation)
        precondition(result.citations.isValid(for: result.answer.markdown))
        changedText = true
        do {
            _ = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: true, question: "Summary",
                                                       progress: { _, _ in }, generate: { _, _ in
                preconditionFailure("Dispatched changed text under the previously approved coverage")
            })
            preconditionFailure("Accepted changed text under an unchanged coverage label")
        } catch ReaderAIBookSummary.Failure.sourceChanged {}
        changedText = false
        states[0] = .missing
        do {
            _ = try await ReaderAIBookSummary.summarize(prepared, allowingPartial: true, question: "Summary",
                                                       progress: { _, _ in }, generate: { _, _ in
                preconditionFailure("Dispatched text after a reviewed page went missing")
            })
            preconditionFailure("A changed summary source was accepted")
        } catch ReaderAIBookSummary.Failure.sourceChanged {}
        print("Reader AI book summary covered ordered batches, retained original numbered citations, and required exact available coverage")
    }

    private static func makeAINoteProvenanceFixture() -> (ReaderAINoteDraft, String, ReaderAICitationTarget) {
        let fingerprint = String(repeating: "e", count: 64)
        let id = ReaderPDFAnchor.originalPages(count: 1)[0]
        let text = "Café carries the record."
        let citation = ReaderAICitationTarget(label: "Page 1", anchor: .pdf(fingerprint: fingerprint, pages: [
            .init(pageID: id, ranges: [0..<text.utf16.count]),
        ]), text: text)
        let markdown = "🧾 The author uses “Café” [[S1]].  \r\n\r\nAn example appears here [[S1]].\r\n\r\n`[[S1]]`"
        let answer = ReaderAIAnswer(formalMarkdown: markdown, question: "Which example?")!
        let review = ReaderAICitationReview(document: answer.document, passage: .init(text: text, citation: citation))
        let source = ReaderAIConversationSource.book(.init(bookID: fingerprint, number: 2), revision: nil)
        return (.init(answer: answer, source: source, review: review), markdown, citation)
    }

    private static func checkAINoteProvenance() throws {
        let (draft, markdown, citation) = makeAINoteProvenanceFixture()
        let prefix = Data("笔记标题\r\n\r\n".utf8)
        let tail = Data("\r\n\r\nOriginal closing paragraph".utf8)
        let body = Data(markdown.utf8)
        let note = prefix + body + tail
        let operation = UUID()
        let block = draft.block(operation: operation, noteBytes: prefix.count..<(prefix.count + body.count))
        precondition(block.validates(in: note) && block.references.count == 2)
        precondition(block.references.allSatisfy {
            $0.target == citation && $0.source.bookScope?.number == 2 && body[$0.answerBytes].elementsEqual("[[S1]]".utf8)
        })
        precondition(block == draft.block(operation: operation, noteBytes: block.noteBytes))
        precondition(block.references[0].answerBytes.lowerBound == "🧾 The author uses “Café” ".utf8.count)
        let encoded = try JSONEncoder().encode(block)
        let restored = try JSONDecoder().decode(ReaderAINoteAnswerBlock.self, from: encoded)
        precondition(restored == block)
        let moved = tail + prefix + body
        let preserved = ReaderAINoteAnswerBlock.preserving([block], from: note, in: moved)
        precondition(preserved.first?.noteBytes.lowerBound == tail.count + prefix.count && preserved.first?.references == block.references)
        let edited = prefix + Data(markdown.replacingOccurrences(of: "example", with: "argument").utf8) + tail
        precondition(!block.validates(in: edited) && ReaderAINoteAnswerBlock.preserving([block], from: note, in: edited).isEmpty)
        let duplicate = body + body
        let first = draft.block(operation: UUID(), noteBytes: 0..<body.count)
        let second = draft.block(operation: UUID(), noteBytes: body.count..<(body.count * 2))
        precondition(ReaderAINoteAnswerBlock.preserving([first, second], from: duplicate, in: body).isEmpty)
        try checkInlineAINoteCitations()
        print("Reader AI note provenance preserved exact UTF-8 occurrences, independent references and unambiguous moved answers")
    }

    private static func checkInlineAINoteCitations() throws {
        let fingerprint = String(repeating: "b", count: 64)
        let pages = ReaderPDFAnchor.originalPages(count: 3)
        let scope = ReaderAIConversationSource.book(.init(bookID: fingerprint, number: 0), revision: nil)
        let noteID = UUID()
        let title = "Inline citations"
        func target(page: Int, label: String? = nil) -> ReaderAICitationTarget {
            let text = "Same excerpt"
            return .init(label: label ?? "Page \(page + 1)",
                         anchor: .pdf(fingerprint: fingerprint, pages: [
                            .init(pageID: pages[page], ranges: [0..<text.utf16.count]),
                         ]), text: text)
        }
        func append(_ markdown: String, to existing: ReaderNoteRevision?, page: Int) throws -> ReaderNoteRevision {
            let citation = target(page: page)
            let answer = ReaderAIAnswer(formalMarkdown: markdown, question: "Where?")!
            let review = ReaderAICitationReview(document: answer.document,
                                               passage: .init(text: "Same excerpt", citation: citation))
            let prefix = existing.map { $0.source + Data("\r\n\r\n".utf8) } ?? Data("Link to [[S99]]\r\n\r\n".utf8)
            let source = prefix + Data(markdown.utf8)
            let block = ReaderAINoteDraft(answer: answer, source: scope, review: review)
                .block(operation: UUID(), noteBytes: prefix.count..<source.count)
            return try ReaderNoteRevision(noteID: noteID, parents: existing.map { [$0] } ?? [],
                                          title: title, source: source, aiAnswer: block)
        }
        let first = try append("🧾 第一段 **[[S1]]** and [[S1]]. Unknown [[S99]].", to: nil, page: 0)
        let second = try append("第二段 café [[S1]].", to: first, page: 1)
        func links(in document: ReaderMarkdownDocument) -> [ReaderAINoteInlineCitations.Link] {
            document.blocks.flatMap { $0.runs.compactMap(document.aiCitation(for:)) }
        }
        let projection = ReaderMarkdownDocument(second.markdown).projectingAICitations(from: second)
        precondition(projection.source.utf8.elementsEqual(second.source))
        precondition(projection.text.contains("🧾 第一段 [1] and [1]. Unknown [[S99]]."))
        precondition(projection.text.contains("第二段 café [1]."))
        let citations = links(in: projection)
        precondition(citations.map(\.citation.target) == [target(page: 0), target(page: 0), target(page: 1)])
        precondition(citations[0].source == citations[1].source && citations[1].source != citations[2].source)
        precondition(Set(citations.map(\.id)).count == 3)
        precondition(projection.previewWikiLinks().map(\.target.name) == ["S99"])
        let ranges = projection.blocks.flatMap(\.runs).filter { projection.aiCitation(for: $0) != nil }
        for (run, link) in zip(ranges, citations) {
            precondition((projection.text as NSString).substring(with: NSRange(run.range)) == "[1]")
            precondition(projection.aiCitation(at: run.range.lowerBound, url: link.url) == link)
            let raw = run.sourceRange!
            precondition((projection.source as NSString).substring(with: NSRange(raw)) == "[[S1]]")
            precondition(projection.sourceSelectionForModeSwitch(NSRange(run.range)) == NSRange(raw))
        }
        precondition(projection.aiCitation(at: ranges[0].range.lowerBound, url: citations[2].url) == nil)
        let forged = "[forged](\(citations[0].url.absoluteString))\r\n\r\n" + second.markdown
        let shifted = ReaderMarkdownDocument(forged).projectingAICitations(from: second)
        precondition(links(in: shifted) == citations && shifted.aiCitation(at: 0) == nil)
        let revealed = projection.revealingProse(at: ranges[0].sourceRange!.lowerBound)
        precondition(revealed.text.contains("**[[S1]]**") && links(in: revealed) == [citations[2]])
        precondition(revealed.previewWikiLinks().map(\.target.name) == ["S99"])
        let edited = second.markdown.replacingOccurrences(of: "第一段", with: "已编辑")
        precondition(links(in: ReaderMarkdownDocument(edited).projectingAICitations(from: second)) == [citations[2]])

        var encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(second)) as! [String: Any]
        var answers = encoded["aiAnswerBlocks"] as! [[String: Any]]
        answers[0]["answerDigest"] = Data(repeating: 0, count: 32).base64EncodedString()
        encoded["aiAnswerBlocks"] = answers
        let invalid = try JSONDecoder().decode(ReaderNoteRevision.self, from: JSONSerialization.data(withJSONObject: encoded))
        let rejected = ReaderMarkdownDocument(invalid.markdown).projectingAICitations(from: invalid)
        precondition(links(in: rejected) == [citations[2]] && rejected.previewWikiLinks().map(\.target.name) == ["S99"])

        let replacement = ReaderSourceCitation(source: scope, target: target(page: 2, label: "Current Page 3"))
        let binding = ReaderAINoteSourceBinding(key: citations[2].source, replacement: replacement)
        let updated = try ReaderNoteRevision(noteID: noteID, parents: [second], title: title, source: second.source,
                                             bindingAISource: binding)
        let rebound = ReaderMarkdownDocument(updated.markdown).projectingAICitations(from: updated)
        precondition(rebound.text == projection.text && rebound.source.utf8.elementsEqual(second.source))
        precondition(links(in: rebound).map(\.citation) == [citations[0].citation, citations[1].citation, replacement])
        try checkAIAnswersExcludedFromNoteLinks(second)

        let tableMarkdown = """
            | 说明 | Details |
            | --- | --- |
            | 🧾 **[[S1]]** and `[[S1]]` end | Unknown [[S99]] |
            """
        let tableA = try append(tableMarkdown, to: nil, page: 0)
        let tableB = try append(tableMarkdown.replacingOccurrences(of: "🧾", with: "第二"), to: tableA, page: 1)
        let preface = "Moved after a preface.\r\n\r\n"
        let tableSource = preface + tableB.markdown
        let tableDocument = ReaderMarkdownDocument(tableSource, inlineTables: true, aiCitationRevision: tableB)
        let tables = tableDocument.blocks.compactMap(\.table)
        precondition(tables.count == 2 && tableDocument.source.utf8.elementsEqual(tableSource.utf8))
        for (index, table) in tables.enumerated() {
            let markers = tableDocument.aiCitationMarkers(in: table.sourceRange)
            let cells = table.citationCells(in: tableSource, markers: markers)
            let cell = cells[table.rows[1].contents[0]]!
            let label = cell.text.runs.first { $0.link != nil }!
            precondition(cells.count == 1 && cell.links.count == 1 && cell.links[label.link!]?.citation.target == target(page: index))
            precondition(label.inlinePresentationIntent?.contains(.stronglyEmphasized) == true)
            precondition(String(cell.text.characters).contains("[1] and [[S1]] end"))
            precondition(table.cellSource(row: 1, column: 0, in: tableSource).contains("**[[S1]]**"))
        }

        let table = tables[0]
        let markers = tableDocument.aiCitationMarkers(in: table.sourceRange)
        let marker = markers[0]
        let forgedCellText = " [\\[1\\]](\(marker.link.url.absoluteString)) end |"
        let forgedTableSource = tableSource.replacingOccurrences(of: " end |", with: forgedCellText)
        let forgedTable = ReaderMarkdownDocument(forgedTableSource, inlineTables: true).blocks.compactMap(\.table)[0]
        let forgedCell = forgedTable.citationCells(in: forgedTableSource, markers: markers)[forgedTable.rows[1].contents[0]]!
        let linkedRuns = forgedCell.text.runs.filter { $0.link != nil }
        precondition(linkedRuns.count == 1 && String(forgedCell.text.characters).contains("[1] end"))
        print("Live Preview rendered independent source links, guarded unknown markers and kept Markdown byte-for-byte")
    }

    private static func checkAIAnswersExcludedFromNoteLinks(_ revision: ReaderNoteRevision) throws {
        // An old-format cache indexed answer markers in prose alongside ordinary wiki links.
        let plain = try ReaderNoteRevision(noteID: revision.noteID, parents: [], title: revision.title, source: revision.source)
        let legacy = ReaderNoteLinkIndex(plain)
        precondition(legacy.links.count > 1 && legacy.links.contains { $0.target.name == "S1" })
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Index.sqlite")
        let database = try ReaderDatabase(url: url)
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        let payload = try JSONEncoder().encode(legacy)
        try runTestSQL("""
            INSERT INTO reader_note_link_index (note, revision, digest, format, payload)
            VALUES ('\(revision.noteID.uuidString)', '\(revision.id.uuidString)', X'\(hex(revision.sourceDigest))', 1, X'\(hex(payload))')
            """, at: url)
        let rebuilt = try database.noteLinkIndex(for: revision)
        precondition(rebuilt.links.map(\.target.name) == ["S99"])
        let reopened = try ReaderDatabase(url: url).noteLinkIndex(for: revision)
        precondition(reopened.links.first?.range == rebuilt.links.first?.range && reopened.links.count == 1)
    }

    private static func checkAIAnswerCitations() {
        let text = "The Cafe\u{0301} example uses two observations."
        let location = ReaderLocation(selector: "epubcfi(/6/2!/4/2,/1:0,/1:44)",
                                      resource: "chapter.xhtml", spineID: "chapter",
                                      publicationRevision: String(repeating: "b", count: 64), quote: text)
        let target = ReaderAICitationTarget(label: "Chapter 1", anchor: .reflow(location), text: text)
        let passage = ReaderAITextPassage(text: text, citation: target)
        precondition(target.isValid)
        let prepared = ReaderAIQuestion(source: .init(title: "Example EPUB", format: "EPUB"),
                                        question: "What does it say?", selection: text, history: [],
                                        citableSelection: passage)!
        precondition(prepared.citationPassages.first?.citation == target && prepared.messages.last!.content.contains("Source text [[S1]]:"))
        precondition(!prepared.messages.last!.content.contains("epubcfi"))
        func review(_ answer: String) -> ReaderAICitationReview {
            ReaderAICitationReview(document: ReaderMarkdownDocument(answer), passage: passage)
        }
        let exact = review("The author writes “Café example” [[S1]].")
        precondition(exact.verified == target && !exact.hasMismatchedQuote && !exact.hasUnsupportedText)
        let paraphrase = review("There are two observations [[S1]].")
        precondition(paraphrase.verified == target && !paraphrase.hasUnsupportedText)
        let mismatch = review("The author writes “three observations” [[S1]].")
        precondition(mismatch.verified == nil && mismatch.hasMismatchedQuote)
        let mixed = review("There are two observations [[S1]].\n\nOther material is cited as [[S2]].")
        precondition(mixed.verified == target && mixed.hasUnsupportedText && !mixed.hasMismatchedQuote)
        let missing = review("There are two observations [[S1]].\n\nUncited content.")
        precondition(missing.verified == target && missing.hasUnsupportedText)
        precondition(review("The token `[[S1]]` is shown as code.").verified == nil)
        precondition(review("An external [link [[S1]]](https://example.invalid).").verified == nil)
        precondition(!exact.isValid(for: "This answer lost its marker."))
        let oversized = String(repeating: "甲", count: 6_001)
        let capped = ReaderAIQuestion(source: .init(title: "Example EPUB"), question: "Q", selection: oversized, history: [],
                                       citableSelection: .init(text: oversized, citation: target))!
        precondition(capped.citationPassages.isEmpty)
        let otherText = "The other chapter mentions Friday."
        let otherTarget = ReaderAICitationTarget(label: "Chapter 2", anchor: .reflow(location), text: otherText)
        let passages = [passage, ReaderAITextPassage(text: otherText, citation: otherTarget)]
        let searchQuestion = ReaderAIQuestion(source: .init(title: "Example EPUB"), question: "Compare the chapters",
                                              selection: nil, history: [.init(question: "Old", excerpt: "Old source", answer: "Previous")],
                                              bookPassages: passages)!
        precondition(searchQuestion.citationPassages == passages && searchQuestion.previousExcerpts == 0)
        precondition(searchQuestion.sourceText == .bookSearch(labels: ["Chapter 1", "Chapter 2"], characters: text.count + otherText.count))
        precondition(searchQuestion.messages.last!.content.contains("Source text [[S2]] · Chapter 2:\n\(otherText)"))
        precondition(!searchQuestion.messages.contains(where: { $0.content.contains("Old source") }))
        let comparison = "The first says “Café example” [[S1]].\n\nThe second says “Friday” [[S2]]."
        let both = ReaderAICitationReview(document: .init(comparison), passages: passages)
        precondition(both.verifiedReferences.map(\.target) == [target, otherTarget] && both.isValid(for: comparison))
        let badFirst = comparison.replacingOccurrences(of: "Café example", with: "Friday")
        let survivingSecond = ReaderAICitationReview(document: .init(badFirst), passages: passages)
        precondition(survivingSecond.hasMismatchedQuote && survivingSecond.verifiedReferences.map(\.number) == [2])
        let badSecond = comparison.replacingOccurrences(of: "Friday", with: "two observations")
        let survivingFirst = ReaderAICitationReview(document: .init(badSecond), passages: passages)
        precondition(survivingFirst.hasMismatchedQuote && survivingFirst.verifiedReferences.map(\.number) == [1])
        precondition(survivingFirst.isValid(for: badSecond) && !both.isValid(for: badSecond.replacingOccurrences(of: "[[S2]]", with: "[[S3]]")))
        let data = try! JSONEncoder().encode(both)
        precondition((try! JSONDecoder().decode(ReaderAICitationReview.self, from: data)) == both)
        print("Reader AI citations checked quotations and markers against the frozen passage and ignored code and external links")
    }

    private static func checkAIQuestionBoundaries() {
        let notePrefix = String(repeating: "甲", count: 12_000)
        var source = ReaderAISource(title: "独立来源", noteMarkdown: notePrefix + "未发送笔记末尾")
        let selection = String(repeating: "👩‍💻", count: 6_000)
        let history = (0..<6).map { index in
            ReaderAIQuestion.PriorTurn(question: "旧问题 \(index)", excerpt: index.isMultiple(of: 2) ? "旧选区 \(index)" : nil,
                                       answer: "旧回答 \(index)" + String(repeating: "乙", count: 4_000))
        }
        let request = ReaderAIQuestion(source: source, question: "  当前问题 \n", selection: selection + "未发送选区末尾", history: history)!
        source.noteMarkdown = "预览显示后修改的笔记"
        precondition(request.question == "当前问题" && request.sourceText == .selection(characters: 6_000))
        precondition(request.excerpt?.utf8.elementsEqual(selection.utf8) == true)
        precondition(request.previousTurns == 4 && request.previousExcerpts == 2)
        precondition(request.messages.map(\.role) == ["system", "user", "assistant", "user", "assistant",
                                                      "user", "assistant", "user", "assistant", "user"])
        precondition(!request.messages[0].content.contains("独立来源") && request.messages.last!.content.contains("Note: 独立来源"))
        precondition(request.messages[2].content.count == 4_000)
        let sent = request.messages.map(\.content).joined()
        for excluded in ["旧问题 0", "旧问题 1", "未发送选区末尾", "未发送笔记末尾", "预览显示后修改的笔记"] {
            precondition(!sent.contains(excluded))
        }
        let note = ReaderAIQuestion(source: .init(title: "笔记", noteMarkdown: notePrefix + "截断"), question: "Q", selection: nil, history: [])!
        precondition(note.sourceText == .note(characters: 12_000) && note.excerpt == notePrefix
                     && !note.messages.last!.content.contains("截断"))

        let current = ReaderAICurrentText(label: "Page 9", isPartial: true, passage: .init(text: "The current page says Friday."))
        let book = ReaderAISource(title: "Test PDF", format: "PDF")
        let aboutPage = ReaderAIQuestion(source: book, question: "What does this page say?", selection: nil,
                                         history: history, currentText: current)!
        precondition(aboutPage.currentScope == current.scope && aboutPage.excerpt == current.passage.text)
        precondition(aboutPage.sourceText == .currentText(current.scope, characters: current.passage.text.count))
        precondition(aboutPage.previousTurns == 4 && aboutPage.previousExcerpts == 0)
        precondition(aboutPage.messages.last!.content.contains("Current reading scope: Page 9"))
        precondition(aboutPage.messages[0].content.contains("State the limited coverage"))
        precondition(!aboutPage.messages.contains { $0.content.contains("旧选区") })
        let selected = ReaderAIQuestion(source: book, question: "Q", selection: "Selected body", history: [], currentText: current)!
        precondition(selected.currentScope == nil && selected.excerpt == "Selected body")
        let empty = ReaderAICurrentText(label: "Page 10", isPartial: false, passage: .init(text: "\n "))
        precondition(ReaderAIQuestion(source: book, question: "Q", selection: nil, history: [], currentText: empty) == nil)

        precondition(ReaderAIPDFAccess(isEncrypted: nil, isLocked: false, allowsCopying: false) == .needsDocument)
        precondition(ReaderAIPDFAccess(isEncrypted: true, isLocked: true, allowsCopying: false) == .locked)
        precondition(ReaderAIPDFAccess(isEncrypted: true, isLocked: false, allowsCopying: false) == .copyingRestricted)
        precondition(ReaderAIPDFAccess(isEncrypted: true, isLocked: false, allowsCopying: true) == .localOnly)
        precondition(ReaderAIPDFAccess(isEncrypted: false, isLocked: false, allowsCopying: true) == .unrestricted)
        print("Reader AI questions froze disclosed passages and history, and classified PDF access before sending")
    }

    private static func checkAIAnswerSource() throws {
        let markdown = "    code $literal$  \r\n\r\n## 结果 🚄 Cafe\u{0301}\r\n\r\n分数 $\\frac{x_i^2}{\\sqrt{y+1}}$。\r\n\r\n"
            + "\\[\r\n\\begin{bmatrix}\r\nα & 2 \\\\\r\n3 & β\r\n\\end{bmatrix}\r\n\\]\r\n"
        let frame = "<think>\r\n推理内容\r\n</think>\r\n"
        let question = "求均值 <检查>\n解释结果"
        let answer = ReaderAIAnswer(completedMessage: frame + markdown, question: question)!
        precondition(answer.source == Data(markdown.utf8) && answer.document.source.utf8.elementsEqual(markdown.utf8))
        precondition(answer.suggestedTitle.utf8.elementsEqual("结果 🚄 Cafe\u{0301}".utf8))
        precondition(answer.document.blocks.flatMap(\.runs).filter { $0.formula?.expression != nil }.count == 2)
        precondition(answer.document.text.contains("code $literal$") && !answer.document.text.contains("推理内容"))
        let note = "现有公式 $x^2$。  \r\n\r\n"
        let insertion = try answer.appending(to: note)
        let bytes = Data(insertion.markdown.utf8)
        precondition(bytes.prefix(note.utf8.count) == Data(note.utf8) && bytes.subdata(in: insertion.answerBytes) == answer.source)
        let appended = ReaderMarkdownDocument(insertion.markdown)
        precondition(appended.blocks.flatMap(\.runs).filter { $0.formula?.expression != nil }.count == 3)
        precondition(appended.text.contains("求均值 <检查> 解释结果"))
        do {
            _ = try answer.appending(to: "旧段落\r\n\r\n  ```swift\r\nlet value = 1\r\n")
            preconditionFailure("Appending inside an open code fence was permitted")
        } catch ReaderAIAnswer.InsertionError.openCodeFence(let line) {
            precondition(line == 3)
        }
        let closed = try answer.appending(to: "旧段落\n~~~\ncode\n~~~~ \n")
        precondition(Data(closed.markdown.utf8).subdata(in: closed.answerBytes) == answer.source)
        print("Reader AI answer preserved decoded Markdown bytes for preview, new notes and appended blocks")
    }

    @MainActor
    private final class HeldTitleGeneration {
        private var start: CheckedContinuation<Void, Never>?
        private var finish: CheckedContinuation<String?, Never>?
        private(set) var cancelled = false

        func waitUntilStarted() async {
            if finish != nil { return }
            await withCheckedContinuation { start = $0 }
        }

        func generate() async -> String? {
            let title = await withCheckedContinuation { continuation in
                finish = continuation
                start?.resume()
                start = nil
            }
            cancelled = Task.isCancelled
            return title
        }

        func complete(with title: String?) {
            finish?.resume(returning: title)
            finish = nil
        }
    }

    @MainActor
    private static func checkAIAnswerTitleDraft() async {
        let manual = ReaderAIAnswerTitleDraft(initialTitle: "初始标题")
        let held = HeldTitleGeneration()
        let initial = Task { await manual.generate { await held.generate() } }
        await held.waitUntilStarted()
        precondition(manual.title == "初始标题" && manual.phase == .generating)
        manual.edit("手动标题")
        held.complete(with: "迟到的模型标题")
        await initial.value
        precondition(held.cancelled && manual.wasEdited && manual.title == "手动标题" && manual.phase == .idle)

        let reopened = ReaderAIAnswerTitleDraft(initialTitle: "初始标题")
        let old = HeldTitleGeneration()
        let oldTask = Task { await reopened.generate { await old.generate() } }
        await old.waitUntilStarted()
        reopened.cancel()
        let current = HeldTitleGeneration()
        let currentTask = Task { await reopened.generate { await current.generate() } }
        await current.waitUntilStarted()
        old.complete(with: "已取消的标题")
        await oldTask.value
        precondition(old.cancelled && reopened.phase == .generating && reopened.title == "初始标题")
        current.complete(with: "本次模型标题")
        await currentTask.value
        precondition(reopened.phase == .idle && reopened.title == "本次模型标题")

        let dismissed = HeldTitleGeneration()
        let dismissedTask = Task { await reopened.generate { await dismissed.generate() } }
        await dismissed.waitUntilStarted()
        dismissedTask.cancel()
        dismissed.complete(with: "关闭后返回")
        await dismissedTask.value
        precondition(dismissed.cancelled && reopened.phase == .idle && reopened.title == "本次模型标题")

        await reopened.generate { nil }
        precondition(reopened.phase == .unavailable(nil) && reopened.title == "本次模型标题")
        print("Reader AI note title followed manual edits, cancellation, retries and late completions")
    }

    @MainActor
    private static func checkMarkdownMath() async throws {
        let markdown = [
            #"样本记作 **$\bar{x}$**，指数为 \(e^{i\pi}\)。"#,
            #"价格从 $5 涨到 $10，转义 \$20。行内代码 `$c$` 保留字面。"#,
            #"未知命令 $\unknown{x}$。"#,
            #"\["#,
            #"\begin{bmatrix}1&\frac{1}{2}\\\sqrt[3]{x}&4\end{bmatrix}"#,
            #"\]"#,
            "",
            "中文**尾部**",
            "",
            "    $z$",
            "",
            "~~~tex",
            #"\(x\)"#,
            "~~~",
            "",
            #"[$a$](https://example.org/$hidden$) 与 [网址](https://example.org/$omit$)。"#,
            "",
            "$$",
            #"\sum_{i=1}^{n} x_i + \int_0^1 t\,dt"#,
            "$$",
            "",
            #"Unclosed \(x continues in ordinary text."#
        ].joined(separator: "\r\n")
        let document = ReaderMarkdownDocument(markdown)
        let formulaRuns = document.blocks.flatMap(\.runs).filter { $0.formula != nil }
        let rendered = formulaRuns.filter { $0.formula?.expression != nil }
        precondition(rendered.map { $0.formula!.expression!.linearText } == [
            "overline(x)", "e^(iπ)", "[[[1, (1)/(2)]; [root(3, x), 4]]]", "a", "∑_(i=1)^(n)x_(i)+∫_(0)^(1)t dt"
        ], "\(rendered.map { $0.formula!.expression!.linearText })")
        precondition(rendered.filter { $0.formula!.display }.count == 2)
        precondition(formulaRuns.contains { $0.formula?.source == #"$\unknown{x}$"# && $0.formula?.expression == nil })
        precondition(ReaderLaTeXMath.expression(#"\frac{x}"#, display: false) == nil)
        precondition(ReaderLaTeXMath.expression(String(repeating: "{", count: 80) + "x" + String(repeating: "}", count: 80),
                                                display: false) == nil)
        precondition(document.source.utf8.elementsEqual(markdown.utf8))
        precondition(document.text.contains(#"$5 涨到 $10，转义 $20"#) && document.text.contains("$c$") && document.text.contains("$z$")
                     && document.text.contains(#"\(x\)"#) && document.text.contains(#"Unclosed \(x continues"#)
                     && !document.text.contains("$omit$"))
        let first = rendered.first!
        let firstSource = document.sourceRanges(in: NSRange(first.range)).flatMap { $0.first }!
        precondition((markdown as NSString).substring(with: NSRange(firstSource)) == #"$\bar{x}$"#)
        precondition(document.translation(in: NSRange(first.range)) == "overline(x)")
        precondition(document.copyWithFormulas(in: NSRange(first.range)) == "overline(x)")
        let speech = document.narration(from: first.range.lowerBound, to: first.range.upperBound)
        let spoken = try await speech.load(speech.position)
        precondition(spoken?.text == "overline(x)" && spoken?.end.offset == first.range.upperBound)
        let tail = (document.text as NSString).range(of: "尾部")
        precondition(document.sourceRanges(in: tail)?.map {
            (markdown as NSString).substring(with: NSRange($0))
        } == ["尾部"])

        let matrix = rendered.first { $0.formula!.display }!.formula!.expression!
        let font = CTFontCreateWithName("Times" as CFString, 22, nil)
        let layout = ReaderEPUBMathLayout(matrix, font: font, color: CGColor(gray: 0, alpha: 1), display: true)
        let size = CGSize(width: 180, height: 120)
        let bitmap = FormulaBitmap.make(size: size)
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.fill(CGRect(origin: .zero, size: size))
        layout.draw(in: bitmap, baseline: CGPoint(x: 20, y: 65))
        precondition(layout.ascent + layout.descent > 44 && FormulaBitmap.hasInk(buffer: bitmap))
        print("Markdown LaTeX formulas preserved the original source, selection text, fallback and native geometry")
    }

    private static func makeSpineSelectionEPUB(in root: URL, changed: Bool = false) throws -> URL {
        let source = root.appending(path: changed ? "Cross chapter changed" : "Cross chapter source")
        let target = source.appendingPathExtension("epub")
        try FileManager.default.createDirectory(at: source.appending(path: "META-INF"), withIntermediateDirectories: true)
        func write(_ value: String, _ path: String) throws { try Data(value.utf8).write(to: source.appending(path: path)) }
        try write("application/epub+zip", "mimetype")
        try write("""
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles>
          <rootfile full-path="book.opf" media-type="application/oebps-package+xml"/>
        </rootfiles></container>
        """, "META-INF/container.xml")
        let chapters = ["start", "auxiliary", "middle", "finish"]
        let manifest = chapters.map { #"<item id="\#($0)" href="\#($0).xhtml" media-type="application/xhtml+xml"/>"# }.joined()
        let spine = chapters.map { #"<itemref idref="\#($0)" linear="\#($0 == "auxiliary" ? "no" : "yes")"/>"# }.joined()
        try write("""
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="id">fixture.spine.selection</dc:identifier><dc:title>Cross chapter fixture</dc:title><dc:language>en</dc:language>
          </metadata><manifest>\(manifest)</manifest><spine page-progression-direction="ltr">\(spine)</spine>
        </package>
        """, "book.opf")
        let before = "Introduction. Begin selected text at the old stone bridge."
        let middle = (1...90).map { index in
            let marker = changed && index == 45 ? "changed" : "example"
            return "<p>Middle panel \(index) contains its original \(marker) and precise line order.</p>"
        }.joined()
        let last = "Finish selected text by the harbor. The rest stays outside the annotation."
        for (name, body) in zip(chapters, ["<p>\(before)</p>", "<p>Auxiliary footnote outside reading order.</p>", middle, "<p>\(last)</p>"]) {
            try write(#"<html xmlns="http://www.w3.org/1999/xhtml"><body>\#(body)</body></html>"#, "\(name).xhtml")
        }
        try zipEPUB(target, source: source, entries: ["META-INF/container.xml", "book.opf"] + chapters.map { "\($0).xhtml" })
        return target
    }

    private static func checkNativeEPUBSpineSelection(in root: URL) async throws {
        let file = try makeSpineSelectionEPUB(in: root)
        let book = try ReaderEPUBPackage(file: file)
        let first = try book.chapter(at: 0)
        let middle = try book.chapter(at: 2)
        let last = try book.chapter(at: 3)
        let lower = (first.text.string as NSString).range(of: "Begin").location
        let upper = NSMaxRange((last.text.string as NSString).range(of: "harbor."))
        let start = ReaderEPUBSpineSelection.Point(section: 0, offset: lower)
        let end = ReaderEPUBSpineSelection.Point(section: 3, offset: upper)
        let picked = try ReaderEPUBSpineSelection.location(from: end, to: start, in: book, revision: "same-edition")!
        let original = "Begin selected text at the old stone bridge.\n\n" + middle.text.string
            + "\n\nFinish selected text by the harbor."
        precondition(picked.content.start == start && picked.content.text == original)
        precondition(picked.content.bounds?[.start] == start && picked.content.bounds?[.end] == end)
        precondition(picked.content.fragments.map(\.section) == [0, 2, 3])
        precondition(picked.content.range(in: 0) == lower..<first.text.length)
        precondition(picked.content.range(in: 2) == 0..<middle.text.length && picked.content.range(in: 3) == 0..<upper)
        precondition(picked.location.mayHaveTruncatedQuote)
        let forward = try ReaderEPUBSpineSelection.location(from: start, to: end, in: book, revision: "same-edition")!
        precondition(forward.location == picked.location)
        let translation = "Begin selected text at the old stone bridge.\n" + middle.text.string
            + "\nFinish selected text by the harbor."
        precondition(picked.content.translationText == translation && forward.content.translationText == translation)
        let upToBoundary = try ReaderEPUBSpineSelection.location(from: start, to: .init(section: 2, offset: 0),
                                                                in: book, revision: "same-edition")!
        precondition(upToBoundary.location.epubRangeEnd == nil && upToBoundary.content.fragments.map(\.section) == [0])
        precondition(upToBoundary.content.translationText == "Begin selected text at the old stone bridge.")
        precondition(ReaderEPUBAnchor.resolve(upToBoundary.location, in: first, revision: "same-edition") == lower..<first.text.length)
        let afterBoundary = try ReaderEPUBSpineSelection.location(from: .init(section: 0, offset: first.text.length), to: end,
                                                                 in: book, revision: "same-edition")!
        precondition(afterBoundary.content.start == .init(section: 2, offset: 0))
        precondition(afterBoundary.content.fragments.map(\.section) == [2, 3])
        precondition(afterBoundary.content.translationText == middle.text.string + "\nFinish selected text by the harbor.")
        let decoded = try JSONDecoder().decode(ReaderLocation.self, from: JSONEncoder().encode(picked.location))
        let roundTrip = try ReaderEPUBSpineSelection.resolve(decoded, in: book, revision: "same-edition")
        precondition(roundTrip?.text == original)
        var displaced = decoded
        displaced.selector = first.pointSelector(at: 0, affinity: .after)
        let savedEnd = decoded.epubRangeEnd!
        displaced.epubRangeEnd = ReaderEPUBRangeEnd(selector: last.pointSelector(at: last.text.length, affinity: .before)!,
                                                    resource: savedEnd.resource, spineID: savedEnd.spineID, textDigest: savedEnd.textDigest)
        let recovered = try ReaderEPUBSpineSelection.resolve(displaced, in: book, revision: "same-edition")
        precondition(recovered?.bounds == picked.content.bounds && recovered?.text == original,
                     "Displaced selectors must recover both endpoints from the complete, unique quote")
        let exactOnly = try ReaderEPUBSpineSelection.resolve(displaced, in: book, revision: "same-edition", requiringExactAnchor: true)
        precondition(exactOnly == nil)
        var missingSelectors = displaced
        missingSelectors.selector = nil
        missingSelectors.epubRangeEnd = ReaderEPUBRangeEnd(selector: "unavailable-selector",
                                                           resource: savedEnd.resource, spineID: savedEnd.spineID, textDigest: savedEnd.textDigest)
        let recoveredFromResources = try ReaderEPUBSpineSelection.resolve(missingSelectors, in: book, revision: "same-edition")
        precondition(recoveredFromResources?.bounds == picked.content.bounds)
        let wrongRevision = try ReaderEPUBSpineSelection.resolve(decoded, in: book, revision: "other-edition")
        precondition(wrongRevision == nil)
        let modified = try ReaderEPUBPackage(file: makeSpineSelectionEPUB(in: root, changed: true))
        let stale = try ReaderEPUBSpineSelection.resolve(decoded, in: modified, revision: "same-edition")
        precondition(stale == nil, "Matching endpoints cannot validate different text in the middle")
        let staleFallback = try ReaderEPUBSpineSelection.resolve(displaced, in: modified, revision: "same-edition")
        precondition(staleFallback == nil, "A matching quote prefix and tail cannot validate a replaced middle")
        var wrongEndpoint = decoded
        let endPoint = decoded.epubRangeEnd!
        wrongEndpoint.epubRangeEnd = ReaderEPUBRangeEnd(selector: endPoint.selector, resource: "start.xhtml",
                                                      spineID: endPoint.spineID, textDigest: endPoint.textDigest)
        let wrong = try ReaderEPUBSpineSelection.resolve(wrongEndpoint, in: book, revision: "same-edition")
        precondition(wrong == nil)
        let tiny = try ReaderEPUBLayout(package: book, chapter: last, configuration: .init(viewport: .init(width: 300, height: 210), appearance: .init(textSize: 145)))
        let selection = roundTrip!.range(in: 3)!
        let page = tiny.pageIndex(forLogicalOffset: selection.lowerBound)!
        precondition(!tiny.selectionRects(for: selection, onPage: page).isEmpty)

        let publisher = ReaderLibrary(root: root.appending(path: "Spine Publisher"))
        let receiver = ReaderLibrary(root: root.appending(path: "Spine Receiver"))
        let imported = try await publisher.importBook(from: file)
        _ = try await receiver.importBook(from: file)
        var anchor = picked.location
        anchor.publicationRevision = imported.id
        try await checkNativeEPUBCitation(in: file, library: publisher, book: imported, anchor: anchor, text: original)
        try await checkReadOnlyEPUB(in: file)
        anchor = displaced
        anchor.publicationRevision = imported.id
        let mark = ReaderTextMark(bookID: imported.id, location: anchor, color: .yellow, note: "Original")
        try await publisher.saveTextMark(mark)
        let create = try await publisher.pendingCloudChanges().first { $0.id == mark.id && $0.kind == .textMark }!
        try ReaderCloudMerge.decode(create)
        _ = try await publisher.prepareCloudUpload(for: create)
        try await publisher.acknowledgeCloudChange(create, systemFields: Data([1]))
        _ = try await receiver.applyCloudCatalogPage([.init(change: create, systemFields: Data([1]))], account: "spine", checkpoint: Data([1]))
        let received = try await receiver.textMarks(for: imported.id)
        precondition(received == [mark])
        let lastPosition = ReaderEPUBAnchor.location(in: last, range: 0..<0, revision: imported.id,
                                                     spineID: book.spine[end.section].resource.id, sectionCount: book.spine.count)!
        try await checkRecoveredSpineMark(in: file, library: receiver, book: imported, mark: mark, content: picked.content,
                                          lastPosition: lastPosition)
        try await receiver.updateTextMark(mark.id, in: imported.generation, note: "Edited on the receiving device", color: .blue)
        let edit = try await receiver.pendingCloudChanges().first { $0.id == mark.id && $0.kind == .textMark }!
        _ = try await receiver.prepareCloudUpload(for: edit)
        try await receiver.acknowledgeCloudChange(edit, systemFields: Data([2]))
        _ = try await publisher.applyCloudCatalogPage([.init(change: edit, systemFields: Data([2]))], account: "spine", checkpoint: Data([1]))
        let edited = try await publisher.textMarks(for: imported.id)
        precondition(edited.map(\.id) == [mark.id] && edited[0].note == "Edited on the receiving device" && edited[0].location == anchor)
        try await publisher.deleteTextMark(mark.id)
        let deleted = try await publisher.pendingCloudChanges().first { $0.id == mark.id && $0.kind == .textMark }!
        precondition(deleted.payload == nil)
        _ = try await receiver.applyCloudCatalogPage([.init(change: deleted, systemFields: Data([3]))], account: "spine", checkpoint: Data([2]))
        let remaining = try await receiver.textMarks(for: imported.id)
        precondition(remaining.isEmpty)
        print("Native EPUB cross-spine anchors, full excerpt validation, single-record edits and deletion passed")
    }

    @MainActor
    private static func checkRecoveredSpineMark(in file: URL, library: ReaderLibrary, book: ReaderBook, mark: ReaderTextMark,
                                                content: ReaderEPUBSpineSelection.Resolved, lastPosition: ReaderLocation) async throws {
        for position in [nil, lastPosition] {
            let session = ReaderEPUBSession(library: library, readingLease: nil)
            defer { session.stop() }
            var readingWrites = 0
            session.setViewport(.init(width: 680, height: 650))
            await session.open(file: file, book: book, edition: nil, initialPosition: position, appearance: .init(),
                               location: { _, _, reading in if reading { readingWrites += 1 } }, restored: nil, external: { _ in })
            await session.reloadMarks()
            for viewport in [CGSize(width: 680, height: 650), CGSize(width: 300, height: 235)] {
                session.setViewport(viewport)
                guard let layout = session.layout, let range = content.range(in: layout.chapter.spineIndex) else {
                    preconditionFailure("The recovered annotation endpoint did not open")
                }
                let highlights = session.displayedHighlights(in: layout)
                precondition(highlights.count == 1 && highlights[0].markID == mark.id && highlights[0].range == range)
                precondition(!layout.selectionRects(for: range, onPage: session.pageIndex).isEmpty)
            }
            let export = try await session.exportNotes(title: book.title)
            let markdown = String(decoding: export.data, as: UTF8.self)
            precondition(markdown.contains("Middle panel 90") && markdown.contains("Finish selected text by the harbor\\."))
            precondition(readingWrites == 0 && session.marks == [mark])
        }
    }

    @MainActor
    private static func checkNativeEPUBCitation(in file: URL, library: ReaderLibrary, book: ReaderBook,
                                                anchor: ReaderLocation, text: String) async throws {
        let session = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
        var navigationWrites = 0
        var locationEvents = 0
        session.setViewport(.init(width: 600, height: 650))
        await session.open(file: file, book: book, edition: nil, initialPosition: nil,
                           appearance: .init(), location: { _, _, reading in
            locationEvents += 1
            if reading { navigationWrites += 1 }
        }, restored: nil, external: { _ in })
        defer { session.stop() }
        guard let initial = session.layout else { throw ReaderFailure.storage("The EPUB test viewport did not open.") }
        let before = session.presentation
        let initialEvents = locationEvents
        let target = ReaderAICitationTarget(label: "Cross-chapter citation", anchor: .reflow(anchor), text: text)
        let opening = Task { await session.openAICitation(target) }
        for _ in 0..<200 where session.presentation == before {
            try await Task.sleep(for: .milliseconds(5))
        }
        let current = session.presentation
        precondition(current != before && locationEvents == initialEvents)
        let layout = session.layout!
        let page = layout.pages[session.pageIndex]
        let pageBounds = CGRect(origin: .zero, size: page.size)
        session.showReadingViewport(pageBounds, for: before)
        session.showReadingViewport(.zero, for: current)
        precondition(!session.canGoBack && session.displayedHighlights(in: layout).isEmpty)

        session.showReadingViewport(pageBounds, for: current)
        for _ in 0..<200 where locationEvents == initialEvents {
            try await Task.sleep(for: .milliseconds(5))
        }
        if locationEvents == initialEvents { opening.cancel() }
        let opened = await opening.value
        let visible = session.displayedHighlights(in: layout)
        precondition(opened && session.canGoBack && locationEvents == initialEvents + 1 && navigationWrites == 0)
        precondition(visible.count == 1 && visible.first?.markID == nil)
        precondition(!session.hasCompletedSelection && session.selectedLocation == nil)
        precondition(visible.first?.range.lowerBound == session.readingOffset)

        let preview = try await session.previewPageTurn(right: true)
        precondition(preview?.layout.chapter.spineIndex == 2)
        precondition(session.commitPageTurn(preview!))
        let next = session.displayedHighlights(in: session.layout!)
        precondition(next.count == 1 && next.first?.range == 0..<session.layout!.chapter.text.length)
        precondition(navigationWrites == 1 && session.displayedHighlights(in: initial).count == 1)

        let previous = session.presentation
        let canceledEvents = locationEvents
        let canceled = Task { await session.openAICitation(target) }
        for _ in 0..<200 where session.presentation == previous {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(session.presentation != previous)
        let abandoned = session.presentation
        session.deactivate()
        session.showReadingViewport(pageBounds, for: abandoned)
        let canceledResult = await canceled.value
        precondition(!canceledResult && locationEvents == canceledEvents)
        precondition(session.displayedHighlights(in: session.layout!).isEmpty)
        print("Native EPUB citation waited for the current viewport, preserved cross-chapter highlighting through a page turn, and ignored a canceled report")
    }

    @MainActor
    private static func checkReadOnlyEPUB(in file: URL) async throws {
        let library = ReaderLibrary(root: file.deletingLastPathComponent().appending(path: "Read-only EPUB QA"))
        let book = try await library.importBook(from: file)
        let editable = ReaderEPUBSession(library: library, readingLease: nil)
        editable.setViewport(.init(width: 620, height: 580))
        await editable.open(file: file, book: book, edition: nil, initialPosition: nil,
                            appearance: .init(), location: { _, _, _ in }, restored: nil, external: { _ in })
        defer { editable.stop() }
        let editablePage = editable.layout!
        let selected = (editablePage.chapter.text.string as NSString).range(of: "Introduction")
        editable.select(Range(selected)!, on: editablePage)
        editable.addTextMark(color: .blue)
        var saved: [ReaderTextMark] = []
        for _ in 0..<200 {
            saved = try await library.textMarks(for: book.id)
            if !saved.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(saved.count == 1 && saved[0].color == .blue)
        let existing = saved[0]
        let changes = try await library.pendingCloudChanges()

        let archive = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
        let appearance = await archive.appearanceStore.load(for: book.generation)
        archive.setViewport(.init(width: 620, height: 580))
        await archive.open(file: file, book: book, edition: nil, initialPosition: nil,
                           appearance: appearance, location: { _, _, _ in }, restored: nil, external: { _ in })
        defer { archive.stop() }
        await archive.reloadMarks()
        precondition(archive.marks.isEmpty)
        let archivePage = archive.layout!
        let other = (archivePage.chapter.text.string as NSString).range(of: "selected text")
        archive.select(Range(other)!, on: archivePage)
        let location = archive.selectedLocation!
        let copied = await archive.selectionText(location.selector!)
        precondition(copied == "selected text" && archive.translationSelectionText() == "selected text")

        archive.addTextMark(color: .yellow)
        archive.saveTextMark(.init(bookID: book.id, location: location, color: .green))
        archive.updateTextMark(existing.id, note: "Archive edit", color: .pink)
        archive.relocateTextMark(existing)
        archive.removeTextMark(existing)
        var enlarged = appearance
        enlarged.textSize += 15
        archive.applyAppearance(enlarged)
        let persistedAppearance = await archive.appearanceStore.load(for: book.generation)
        precondition(persistedAppearance == appearance)
        // Allow any scheduled library writes to reach the actor before checking the durable state.
        try await Task.sleep(for: .milliseconds(100))
        let persisted = try await library.textMarks(for: book.id)
        let pending = try await library.pendingCloudChanges()
        precondition(persisted == [existing] && pending == changes && archive.marks.isEmpty)
        print("Read-only native EPUBs retained selection text and rejected annotation and appearance writes")
    }

    @MainActor
    private static func checkNativeEPUBApproximateResume(in root: URL) async throws {
        let file = try makeEPUB(in: root, name: "Native approximate resume",
                                chapterMarkup: "<html><body><p>First chapter anchor begins before the old oak tree.</p></body></html>",
                                notesMarkup: "<html><body><p>Nonlinear note anchor only belongs to the note.</p></body></html>",
                                additionalChapters: [
                                    "<html><body><p>A👩‍💻B</p></body></html>",
                                    "<html><body><p>Last chapter ends beside a wooden pier.</p></body></html>"
                                ])
        let library = ReaderLibrary(root: root.appending(path: "Native approximate resume library"))
        let imported = try await library.importBook(from: file)
        let publication = try ReaderEPUBPackage(file: file)
        let first = try publication.chapter(at: 0)
        let note = try publication.chapter(at: 1)
        let last = try publication.chapter(at: 3)
        precondition(publication.spine.map(\.isLinear) == [true, false, true, true])

        let missing = ReaderLocation(selector: "retired-cfi", resource: "missing.xhtml", spineID: "retired",
                                     publicationRevision: imported.id, quote: "B", progression: 0.625, sectionProgression: 0.99)
        let saved = try await library.savePosition(missing, for: imported.id, reachedEnd: false)
        let state = try await library.readingState(for: imported.id)
        precondition(saved?.location == missing && state?.book.primaryPosition == saved)

        var known = missing
        known.spineID = publication.spine[0].resource.id
        known.resource = first.reference.path
        known.quote = "No longer matches"
        known.progression = 0.875
        known.sectionProgression = 0.25
        var noChapterFraction = known
        noChapterFraction.sectionProgression = nil
        var nonlinear = missing
        nonlinear.progression = 0.375
        var end = missing
        end.progression = 1
        var onlyOldChapterFraction = missing
        onlyOldChapterFraction.progression = nil
        var exact = ReaderEPUBAnchor.location(in: note, range: 10..<10, revision: imported.id,
                                              spineID: publication.spine[1].resource.id, sectionCount: 4)!
        exact.progression = 0.875
        exact.sectionProgression = 0.99

        struct Scenario {
            let name: String
            let position: ReaderLocation?
            let section: Int
            let offset: Int
            var exact = false
        }
        let scenarios: [Scenario] = [
            .init(name: "unknown chapter at whole-book fraction", position: nil, section: 2, offset: 1),
            .init(name: "known chapter with its own fraction", position: known, section: 0, offset: first.text.length / 4),
            .init(name: "known chapter without its own fraction", position: noChapterFraction, section: 3, offset: last.text.length / 2),
            .init(name: "global fraction within an auxiliary section", position: nonlinear, section: 2, offset: 0),
            .init(name: "global fraction at the end", position: end, section: 3, offset: last.text.length),
            .init(name: "unknown chapter without a global fraction", position: onlyOldChapterFraction, section: 0, offset: 0),
            .init(name: "valid source anchor in a nonlinear section", position: exact, section: 1, offset: 10, exact: true)
        ]
        let book = state!.book
        for scenario in scenarios {
            let session = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
            defer { session.stop() }
            var confirmed = false
            var readingWrites = 0
            session.setViewport(.init(width: 520, height: 475))
            await session.open(file: file, book: book, edition: nil, initialPosition: scenario.position, appearance: .init(),
                               location: { _, _, reading in if reading { readingWrites += 1 } },
                               restored: { confirmed = true }, external: { _ in })
            guard let layout = session.layout, layout.chapter.spineIndex == scenario.section,
                  session.readingOffset == scenario.offset else {
                throw ReaderFailure.storage("Incorrect EPUB resume for \(scenario.name).")
            }
            session.showReadingViewport(CGRect(origin: .zero, size: layout.pages[session.pageIndex].size), for: session.presentation)
            precondition(confirmed == scenario.exact && readingWrites == 0, scenario.name)
        }
        let beginning = ReaderEPUBAnchor.location(in: first, range: 0..<0, revision: imported.id,
                                                  spineID: publication.spine[0].resource.id, sectionCount: 4)!
        for scenario in scenarios {
            let session = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
            defer { session.stop() }
            var locations: [(position: ReaderLocation, writing: Bool)] = []
            session.setViewport(.init(width: 520, height: 475))
            await session.open(file: file, book: book, edition: nil, initialPosition: scenario.exact ? beginning : exact,
                               appearance: .init(), location: { locations.append(($0, $2)) },
                               restored: nil, external: { _ in })
            let target = scenario.position ?? missing
            let origin = session.presentation
            if !scenario.exact {
                let bookmark = await session.goToAnchor(target, recordsReading: true)
                precondition(bookmark == nil && session.presentation == origin && !session.canGoBack)
                session.clearPositionError()
            }
            if target == onlyOldChapterFraction {
                let unavailable = await session.resumeReading(at: target)
                precondition(unavailable == nil && session.presentation == origin && session.positionError != nil)
                continue
            }
            locations.removeAll()
            let resume = Task { await session.resumeReading(at: target) }
            for _ in 0..<200 where session.presentation == origin { try await Task.sleep(for: .milliseconds(10)) }
            guard let layout = session.layout, layout.chapter.spineIndex == scenario.section,
                  session.readingOffset == scenario.offset, session.presentation != origin else {
                resume.cancel()
                throw ReaderFailure.storage("Incorrect active EPUB resume for \(scenario.name).")
            }
            precondition(locations.isEmpty && !session.canGoBack, scenario.name)
            let visible = CGRect(origin: .zero, size: layout.pages[session.pageIndex].size)
            session.showReadingViewport(visible, for: origin)
            await Task.yield()
            precondition(locations.isEmpty && !session.canGoBack, scenario.name)
            session.showReadingViewport(visible, for: session.presentation)
            let restored = await resume.value
            precondition((restored != nil) == scenario.exact && session.canGoBack, scenario.name)
            precondition((session.positionError == nil) == scenario.exact, scenario.name)
            precondition(locations.count == (scenario.exact ? 0 : 1) && locations.allSatisfy { !$0.writing }, scenario.name)
            if !scenario.exact {
                precondition(locations.first?.position.resource == layout.chapter.reference.path, scenario.name)
            }

            let current = session.presentation
            let section = layout.chapter.spineIndex
            let canceled = Task { await session.resumeReading(at: scenario.exact ? missing : exact) }
            for _ in 0..<200 where session.presentation == current { try await Task.sleep(for: .milliseconds(10)) }
            precondition(session.presentation != current)
            canceled.cancel()
            let unconfirmed = await canceled.value
            precondition(unconfirmed == nil && session.layout?.chapter.spineIndex == section)
        }
        let after = try await library.readingState(for: book.id)
        precondition(after?.book.primaryPosition == saved)
        print("Native approximate EPUB opening and active resume shared progress recovery, preserved the candidate and canceled stale layouts")
    }

    @MainActor
    private static func checkNativeEPUBChapterPath(in root: URL) async throws {
        let quote = "The courier reached the lighthouse before dawn."
        let repeated = "The wet stones mark the entrance."
        let navigation = """
        <nav epub:type="toc"><ol>
          <li><span>Volume One</span><ol><li><a href="chapter.xhtml">Arrival</a></li></ol></li>
          <li><span>Volume   Two</span><ol><li><a href="chapter-2.xhtml">Arrival</a></li></ol></li>
          <li><span>Ambiguous</span><ol>
            <li><a href="chapter.xhtml">Arrival</a></li><li><a href="chapter-2.xhtml">Arrival</a></li>
          </ol></li>
        </ol></nav>
        """
        let file = try makeEPUB(in: root, name: "Native chapter path",
                                chapterMarkup: "<html><body><p>Wrong shore. \(quote)</p></body></html>",
                                additionalChapters: ["<html><body><p>Correct shore. \(quote)</p><p>\(repeated) \(repeated)</p></body></html>"],
                                navigationLists: navigation)
        let library = ReaderLibrary(root: root.appending(path: "Native chapter path library"))
        let book = try await library.importBook(from: file)
        let package = try ReaderEPUBPackage(file: file)
        let first = try package.chapter(at: 0)
        let second = try package.chapter(at: 1)
        let matched = (second.text.string as NSString).range(of: quote)
        let range = matched.location..<NSMaxRange(matched)
        let decoy = (first.text.string as NSString).range(of: quote)
        let titlePath = #"["Volume Two","Arrival"]"#
        var resume = ReaderLocation(selector: first.pointSelector(at: decoy.location, affinity: .after),
                                    resource: "renamed.xhtml", spineID: "old-chapter", chapterPath: titlePath,
                                    selectorVersion: 1, publicationRevision: book.id, quote: quote,
                                    progression: 0, sectionProgression: 0)
        let highlight = ReaderLocation(selector: "invalid", resource: resume.resource, spineID: resume.spineID,
                                       chapterPath: titlePath, selectorVersion: 1, publicationRevision: book.id, quote: quote)
        let mark = ReaderTextMark(bookID: book.id, location: highlight, color: .yellow, note: "Legacy highlight")
        try await library.saveTextMark(mark)

        let session = ReaderEPUBSession(library: library, readingLease: nil)
        defer { session.stop() }
        var emitted: ReaderLocation?
        var confirmed = false
        var readingWrites = 0
        session.setViewport(.init(width: 620, height: 540))
        await session.open(file: file, book: book, edition: nil, initialPosition: resume, appearance: .init(),
                           location: { location, _, reading in
            emitted = location
            if reading { readingWrites += 1 }
        }, restored: { confirmed = true }, external: { _ in })
        guard let layout = session.layout, layout.chapter.spineIndex == 1, session.readingOffset == range.lowerBound else {
            throw ReaderFailure.storage("A displaced legacy CFI resolved to the wrong chapter despite the unique saved title path.")
        }
        session.showReadingViewport(CGRect(origin: .zero, size: layout.pages[session.pageIndex].size), for: session.presentation)
        precondition(confirmed && emitted?.chapterPath == titlePath && readingWrites == 0)
        await session.reloadMarks()
        let displayed = session.displayedHighlights(in: layout)
        precondition(displayed.count == 1 && displayed[0].markID == mark.id && displayed[0].range == range && session.marks == [mark])
        session.select(range, on: layout)
        precondition(session.selectedLocation?.chapterPath == titlePath)

        let before = session.presentation
        resume.selector = nil
        for (path, revision, text) in [
            (#"["Ambiguous","Arrival"]"#, book.id, quote),
            (titlePath, "another-edition", quote),
            (titlePath, book.id, repeated),
            (titlePath, book.id, "This quote does not occur in the chapter.")
        ] {
            var rejected = resume
            rejected.chapterPath = path
            if path != titlePath { rejected.selector = first.pointSelector(at: decoy.location, affinity: .after) }
            rejected.publicationRevision = revision
            rejected.quote = text
            let destination = await session.goToAnchor(rejected, recordsReading: true)
            precondition(destination == nil && session.presentation == before && readingWrites == 0)
            session.clearPositionError()
        }

        let other = ReaderEPUBSession(library: library, readingLease: nil)
        defer { other.stop() }
        other.setViewport(.init(width: 330, height: 240))
        await other.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: .init(textSize: 145),
                         location: { _, _, reading in if reading { readingWrites += 1 } }, restored: nil, external: { _ in })
        let original = other.presentation
        let jump = Task { await other.goToAnchor(resume, recordsReading: true) }
        for _ in 0..<200 where other.presentation == original {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard other.presentation != original, let destination = other.layout else {
            jump.cancel()
            throw ReaderFailure.storage("The legacy bookmark did not navigate to its saved chapter path.")
        }
        precondition(destination.chapter.spineIndex == 1 && other.readingOffset == range.lowerBound && readingWrites == 0)
        other.showReadingViewport(CGRect(origin: .zero, size: destination.pages[other.pageIndex].size), for: other.presentation)
        let jumped = await jump.value
        precondition(jumped?.chapterPath == titlePath && readingWrites == 1 && other.canGoBack)
        print("Native EPUB chapter paths restored a legacy resume, bookmark and highlight with verified quotes")
    }

    private static func checkNativeEPUBAnchors(in root: URL) throws {
        let passage = "書庫 Café🙂 ＆ 範圍"
        let markup = """
            <html><body><p>One \(passage) end.</p><p>Two \(passage) then.</p>
            <p>Original chapter anchor</p></body></html>
            """
        let file = try makeEPUB(in: root, name: "Native anchors", chapterMarkup: markup)
        let package = try ReaderEPUBPackage(file: file)
        let chapter = try package.chapter(at: 0)
        let text = chapter.text.string as NSString
        let first = text.range(of: passage)
        let second = text.range(of: passage, options: .backwards)
        let firstRange = first.location..<NSMaxRange(first)
        let secondRange = second.location..<NSMaxRange(second)
        guard var current = ReaderEPUBAnchor.location(in: chapter, range: secondRange, revision: "original",
                                                       spineID: "chapter", sectionCount: 1) else {
            preconditionFailure("Missing native selection anchor")
        }
        precondition(ReaderEPUBAnchor.resolve(current, in: chapter, revision: "original") == secondRange)
        let revision = String(repeating: "a", count: 64)
        let subsection = chapter.text.paragraphs[1]
        let currentText = ReaderAICurrentText.reflow(in: chapter, within: subsection, at: secondRange.lowerBound,
                                                    revision: revision, spineID: "chapter", sectionCount: 1, label: "Second section")!
        precondition(!currentText.scope.isPartial && currentText.passage.text == "Two \(passage) then.")
        precondition(currentText.passage.citation?.reflowRange(in: chapter, revision: revision) == subsection)
        var mismatchedAnchor = ReaderEPUBAnchor.location(in: chapter, range: secondRange, revision: revision,
                                                        spineID: "chapter", sectionCount: 1)!
        mismatchedAnchor.selector = "epubcfi(/999/999)"
        mismatchedAnchor.prefix = "Two"
        mismatchedAnchor.suffix = "then."
        let mismatchedCitation = ReaderAICitationTarget(label: "Second occurrence", anchor: .reflow(mismatchedAnchor), text: passage)
        guard ReaderEPUBAnchor.resolve(mismatchedAnchor, in: chapter, revision: revision) == secondRange,
              mismatchedCitation.reflowRange(in: chapter, revision: revision, requiringExactAnchor: true) == nil else {
            throw ReaderFailure.storage("A citation must require the saved anchor even when quote search finds the passage.")
        }
        let longText = String(repeating: "👩‍💻", count: 1_500)
        let currentSectionFile = try makeEPUB(in: root, name: "Current section",
                                              chapterMarkup: "<html><body><p>\(longText) Friday \(longText)</p></body></html>")
        let longChapter = try ReaderEPUBPackage(file: currentSectionFile).chapter(at: 0)
        let longScope = 0..<longChapter.text.length
        let bounded = ReaderAICurrentText.reflow(in: longChapter, within: longScope, at: longText.utf16.count,
                                                revision: revision, spineID: "chapter", sectionCount: 1, label: "Long section")!
        precondition(bounded.scope.isPartial && bounded.passage.text.contains(" Friday "))
        precondition(bounded.passage.text.utf16.count <= ReaderAICurrentText.maximumCharacters)
        precondition(bounded.passage.text.first == "👩‍💻" && bounded.passage.text.last == "👩‍💻")
        precondition(bounded.passage.citation?.reflowRange(in: longChapter, revision: revision) != nil)
        let atEnd = ReaderAICurrentText.reflow(in: longChapter, within: longScope, at: longScope.upperBound,
                                              revision: revision, spineID: "chapter", sectionCount: 1, label: "Long section")!
        precondition(atEnd.scope.isPartial && atEnd.passage.text.last == "👩‍💻")
        let location = ReaderEPUBAnchor.location(in: chapter, range: secondRange, revision: revision,
                                                 spineID: "chapter", sectionCount: 1)!
        let cite = ReaderAICitationTarget(label: "Chapter", anchor: .reflow(location), text: passage)
        precondition(cite.reflowRange(in: chapter, revision: revision) == secondRange)
        precondition(cite.reflowRange(in: chapter, revision: revision, requiringExactAnchor: true) == secondRange)
        precondition(cite.reflowRange(in: chapter, revision: String(repeating: "b", count: 64)) == nil)
        let mismatch = ReaderAICitationTarget(label: "Chapter", anchor: .reflow(location), text: "A different passage")
        precondition(mismatch.reflowRange(in: chapter, revision: revision) == nil)
        let answer = "The passage includes “Café🙂” [[S1]]."
        let review = ReaderAICitationReview(document: .init(answer), passage: .init(text: passage, citation: cite))
        let turn = ReaderAIRecordedTurn(id: UUID(), source: .book(.init(bookID: revision, number: 0), revision: nil),
                                        generation: 0, parentID: nil, createdAt: .now, question: "What appears in the chapter?",
                                        answer: answer, citations: review, currentScope: currentText.scope)
        precondition(turn.citations?.verified == cite && turn.isValid)
        let encoded = try JSONEncoder().encode(turn)
        try ReaderCloudMerge.decode(.init(kind: .aiTurn, id: turn.recordID, version: "citation-fixture", payload: encoded))
        let replayed = try JSONDecoder().decode(ReaderAIRecordedTurn.self, from: encoded)
        precondition(replayed == turn && replayed.citations?.verified?.reflowRange(in: chapter, revision: revision) == secondRange)
        current.prefix = "Two"
        current.suffix = "then."
        current.selector = chapter.selector(for: firstRange)
        // On this revision the quote agrees with a valid structural address, even if repeated.
        precondition(ReaderEPUBAnchor.resolve(current, in: chapter, revision: "original") == firstRange)
        precondition(ReaderEPUBAnchor.resolve(current, in: chapter, revision: "revised") == secondRange)
        current.prefix = nil
        current.suffix = nil
        precondition(ReaderEPUBAnchor.resolve(current, in: chapter, revision: "revised") == nil)

        let decomposed = try makeEPUB(in: root, name: "Canonical anchors",
                                     chapterMarkup: "<html><body><p>Cafe\u{0301}🙂  脚注结尾</p></body></html>")
        let composed = try ReaderEPUBPackage(file: decomposed).chapter(at: 0)
        let hint = ReaderLocation(selector: "unsupported", resource: "chapter.xhtml", publicationRevision: "older",
                                  quote: "Café🙂 脚注结尾")
        precondition(ReaderEPUBAnchor.resolve(hint, in: composed, revision: "changed") == 0..<composed.text.length)

        let longBody = "开始" + String(repeating: "書庫 ", count: 1600) + "结束"
        let longFile = try makeEPUB(in: root, name: "Native large excerpt", chapterMarkup: "<html><body><p>\(longBody)</p></body></html>")
        let partlySaved = try ReaderEPUBPackage(file: longFile).chapter(at: 0)
        guard var extended = ReaderEPUBAnchor.location(in: partlySaved, range: 0..<partlySaved.text.length, revision: "before",
                                                        spineID: "chapter", sectionCount: 1), let extent = extended.quoteExtent else {
            preconditionFailure("Missing long quotation extent")
        }
        precondition(ReaderEPUBAnchor.resolve(extended, in: partlySaved, revision: "after") == 0..<partlySaved.text.length)
        extended.quoteExtent = ReaderQuoteExtent(length: extent.length, tail: extent.tail, checksum: extent.checksum &+ 1)
        precondition(ReaderEPUBAnchor.resolve(extended, in: partlySaved, revision: "after") == nil)
        print("Native EPUB anchor matching, Unicode normalization, duplicate quote recovery and long excerpt verification passed")
    }

    private static func checkNativeEPUBLayout(in root: URL) throws {
        let sample = "天地玄黃，宇宙洪荒。 甲🙂乙，<ruby>漢<rt>かん</rt></ruby>。 Mixed English and <bdi dir=\"rtl\">كلام عربي</bdi>。"
        let paragraphs = (1...24).map { "<p>\($0) \(sample)</p>" }.joined()
        let head = #"<head><title>Layout</title><link rel="stylesheet" href="layout.css"/></head>"#
        let horizontal = "<html>\(head)<body><h1>Core Text</h1><p><img src=\"cover.png\" alt=\"Cover\"/></p>"
            + "<p dir=\"rtl\">L10 كلام عربي L20</p>\(paragraphs)<p>原文定位測試</p></body></html>"
        let vertical = "<html>\(head)<body class=\"vertical\"><h1>縱排</h1>"
            + "<p><span id=\"authored\" style=\"letter-spacing: 0.1em;\">English</span></p>\(paragraphs)</body></html>"
        let url = try makeEPUB(in: root, name: "Native Layout", chapterMarkup: horizontal, notesMarkup: vertical, notesLinear: true,
                               stylesheet: "@charset \"UTF-8\"; body.vertical { writing-mode: vertical-rl; font-size: 22px; }\n"
                                 + "html > body p { line-height: 1.4; }", pageDirection: "rtl")
        let book = try ReaderEPUBPackage(file: url)
        let chapter = try book.chapter(at: 0)
        let config = ReaderEPUBLayout.Configuration(viewport: CGSize(width: 385, height: 365), appearance: ReaderWebAppearance(columns: .single))
        let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: config)
        precondition(layout.writingMode == .horizontal && layout.pages.count > 3)
        precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)
        let match = (chapter.text.string as NSString).range(of: "原文定位測試")
        let range = match.location..<NSMaxRange(match)
        guard let selector = chapter.selector(for: range), let index = layout.pageIndex(forSelector: selector),
              let rect = layout.selectionRects(for: range, onPage: index).first,
              let hit = layout.hit(at: CGPoint(x: rect.midX, y: rect.midY), onPage: index) else {
            preconditionFailure("Native reflow selection was not hittable")
        }
        precondition(range.contains(hit.logicalOffset) && chapter.text.logicalOffset(of: hit.source, affinity: hit.affinity) == hit.logicalOffset)
        let leading = layout.selectionCaret(at: range.lowerBound, edge: .start, onPage: index)!
        let trailing = layout.selectionCaret(at: range.upperBound, edge: .end, onPage: index)!
        precondition(leading.knob.x < trailing.knob.x && leading.knob.y < leading.bar.minY && trailing.knob.y > trailing.bar.maxY)
        let boundary = layout.logicalRange(onPage: 0)!.upperBound
        precondition(layout.selectionCaret(at: boundary, edge: .end, onPage: 0) != nil)
        precondition(layout.selectionCaret(at: boundary, edge: .start, onPage: 0) == nil)
        precondition(layout.selectionCaret(at: boundary, edge: .start, onPage: 1) != nil)
        let emoji = (chapter.text.string as NSString).range(of: "🙂").location
        precondition(layout.selectionCaret(at: emoji + 1, edge: .start, onPage: layout.pageIndex(forLogicalOffset: emoji)!) == nil)
        var large = config.appearance
        large.textSize = 155
        let reflow = try ReaderEPUBLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 520, height: 430), appearance: large))
        guard let newIndex = reflow.pageIndex(forSelector: selector) else { preconditionFailure("CFI lost after reflow") }
        precondition(reflow.visibleText(onPage: newIndex).contains("原文定位測試"))
        for page in reflow.pages.indices {
            if let start = reflow.startSelector(onPage: page) { precondition(reflow.pageIndex(forSelector: start) == page) }
        }
        let bidi = (chapter.text.string as NSString).range(of: "L10 كلام عربي L20")
        guard let bidiPage = layout.pageIndex(forLogicalOffset: bidi.location) else { preconditionFailure("Missing bidi text") }
        precondition(layout.selectionRects(for: bidi.location..<NSMaxRange(bidi), onPage: bidiPage).count >= 2)
        let rtl = (chapter.text.string as NSString).range(of: "كلام عربي")
        let rtlStart = layout.selectionCaret(at: rtl.location, edge: .start, onPage: bidiPage)!
        let rtlEnd = layout.selectionCaret(at: NSMaxRange(rtl), edge: .end, onPage: bidiPage)!
        precondition(rtlStart.knob.x > rtlEnd.knob.x)

        let columns = try ReaderEPUBLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 840, height: 370), appearance: ReaderWebAppearance(columns: .double)))
        let spread = columns.pages[0].columns
        precondition(spread.count == 2 && spread[0].bounds.minX > spread[1].bounds.minX)
        let verticalChapter = try book.chapter(at: 1)
        let verticalLayout = try ReaderEPUBLayout(package: book, chapter: verticalChapter, configuration: config)
        precondition(verticalLayout.writingMode == .verticalRightToLeft && verticalLayout.pages.count > 1)
        precondition(verticalLayout.pages.indices.map { verticalLayout.visibleText(onPage: $0) }.joined() == verticalChapter.text.string)
        let verticalLines = verticalLayout.pages[0].columns[0].lines
        precondition(verticalLines.count >= 3 && verticalLines[0].baseline.x > verticalLines[1].baseline.x)
        let word = (verticalChapter.text.string as NSString).range(of: "天地玄黃")
        guard let verticalPage = verticalLayout.pageIndex(forLogicalOffset: word.location),
              let verticalRect = verticalLayout.selectionRects(for: word.location..<NSMaxRange(word), onPage: verticalPage).first,
              let verticalHit = verticalLayout.hit(at: CGPoint(x: verticalRect.midX, y: verticalRect.midY), onPage: verticalPage) else {
            preconditionFailure("Missing vertical hit")
        }
        precondition((word.location...NSMaxRange(word)).contains(verticalHit.logicalOffset))
        let verticalStart = verticalLayout.selectionCaret(at: word.location, edge: .start, onPage: verticalPage)!
        let verticalEnd = verticalLayout.selectionCaret(at: NSMaxRange(word), edge: .end, onPage: verticalPage)!
        precondition(verticalStart.bar.width > verticalStart.bar.height && verticalStart.knob.x > verticalStart.bar.maxX)
        precondition(verticalEnd.knob.x < verticalEnd.bar.minX && verticalStart.knob.y < verticalEnd.knob.y)

        let verticalCSS = ReaderEPUBCSS(sources: ["body { writing-mode: vertical-rl; font-size: 22px; }"], chapter: verticalChapter)
        let typography = try ReaderEPUBTypography(chapter: verticalChapter, stylesheet: verticalCSS,
                                                  appearance: config.appearance)
        var tight = config.appearance
        tight.letterSpacing = .tight
        let override = try ReaderEPUBTypography(chapter: verticalChapter, stylesheet: verticalCSS,
                                                appearance: tight)
        let authored = verticalChapter.element(withFragment: "authored")!.range.lowerBound + 2
        let english = (verticalChapter.text.string as NSString).range(of: "Mixed English").location + 6
        let plain = english + 2
        let spacing = NSAttributedString.Key(kCTKernAttributeName as String)
        let liftKey = ReaderEPUBTypography.verticalDescenderLift
        let authoredKern = typography.attributed.attribute(spacing, at: authored, effectiveRange: nil) as? NSNumber
        let tightKern = override.attributed.attribute(spacing, at: plain, effectiveRange: nil) as? NSNumber
        let descenderLift = typography.attributed.attribute(liftKey, at: plain, effectiveRange: nil) as? NSNumber
        precondition(authoredKern.map { abs($0.doubleValue - 2.2) < 0.01 } == true)
        precondition(typography.attributed.attribute(spacing, at: plain, effectiveRange: nil) == nil)
        precondition(tightKern.map { $0.doubleValue < 0 } == true)
        precondition(descenderLift.map { (22 * 0.13...22 * 0.15).contains($0.doubleValue) } == true)
        precondition(typography.attributed.attribute(liftKey, at: plain + 1, effectiveRange: nil) == nil)
        precondition(typography.attributed.attribute(liftKey, at: word.location, effectiveRange: nil) == nil)
        let raisedWord = typography.attributed.attributedSubstring(from: NSRange(location: english, length: 7))
        let standardWord = NSMutableAttributedString(attributedString: raisedWord)
        standardWord.removeAttribute(liftKey, range: NSRange(location: 0, length: standardWord.length))
        let raisedLine = CTLineCreateWithAttributedString(raisedWord)
        let standardLine = CTLineCreateWithAttributedString(standardWord)
        precondition(abs(CTLineGetOffsetForStringIndex(raisedLine, 3, nil) - CTLineGetOffsetForStringIndex(standardLine, 3, nil)) < 0.01)

        let size = layout.pages[0].size
        guard let bitmap = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { preconditionFailure("Missing native bitmap") }
        bitmap.translateBy(x: 0, y: size.height)
        bitmap.scaleBy(x: 1, y: -1)
        layout.draw(page: 0, in: bitmap)
        let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
        let blue = (0..<bitmap.height).contains { row in
            (0..<bitmap.width).contains { column in
                let pixel = row * bitmap.bytesPerRow + column * 4
                return pixels[pixel] < 60 && (40...100).contains(pixels[pixel + 1]) && pixels[pixel + 2] > 150
            }
        }
        precondition(blue, "The inline image should have been drawn from the EPUB")
        try checkVerticalDescenderDrawing(in: root)
        print("Native Core Text pagination, reflow anchors, bidi highlights, vertical hits and EPUB image rendering passed")
    }

    private static func checkNativeEPUBFloatingImages(in root: URL) throws {
        let prose = String(repeating: "Short words wrap beside the image and continue below. ", count: 16)
        let title = "The caption stays anchored."
        let left = """
            <html xmlns="http://www.w3.org/1999/xhtml">
            <head><link rel="stylesheet" href="layout.css"/></head><body>
              <figure><a href="#next"><img src="cover.png" class="left" alt="Sample illustration"/></a>
                <figcaption id="caption">\(title)</figcaption>
              </figure><p id="next">\(prose)</p>
            </body></html>
            """
        let right = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
              <p><img src="cover.png" style="float: right; width: 22%" alt="Illustration"/>\(prose)</p>
            </body></html>
            """
        let url = try makeEPUB(in: root, name: "Native floating illustrations", chapterMarkup: left, notesMarkup: right,
                               notesLinear: true, stylesheet: ".left { float: left; width: 80px; }")
        let book = try ReaderEPUBPackage(file: url)
        let viewport = CGSize(width: 360, height: 420)
        var appearance = ReaderWebAppearance(columns: .single)
        for section in 0...1 {
            let chapter = try book.chapter(at: section)
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: .init(viewport: viewport, appearance: appearance))
            let first = layout.pages[0]
            precondition(first.floatingImages.count == 1)
            let float = first.floatingImages[0]
            let column = first.columns[0]
            precondition(abs(float.rect.height / float.rect.width - 2) < 0.001)
            let expectedWidth = section == 0 ? 80 : column.bounds.width * 0.22
            precondition(abs(float.rect.width - expectedWidth) < 0.1)
            precondition(section == 0 ? float.rect.minX == column.bounds.minX : float.rect.maxX == column.bounds.maxX)
            let beside = column.lines.filter {
                $0.baseline.y > float.rect.minY && $0.baseline.y < float.rect.maxY && $0.bounds.width > 2
            }
            precondition(beside.count > 2)
            precondition(beside.allSatisfy {
                section == 0 ? $0.bounds.minX >= float.exclusion.maxX - 0.5 : $0.bounds.maxX <= float.exclusion.minX + 0.5
            })
            precondition(column.lines.contains { $0.bounds.minY >= float.exclusion.maxY && $0.bounds.width > column.bounds.width * 0.8 })
            precondition(layout.pages.flatMap(\.floatingImages).count == 1)
            precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)
            let center = CGPoint(x: float.rect.midX, y: float.rect.midY)
            precondition(layout.hit(at: center, onPage: 0) == nil)
            if section == 0 {
                precondition(layout.graphicalLink(at: center, onPage: 0) == .book(.init(path: "chapter.xhtml", fragment: "next")))
                let caption = chapter.element(withFragment: "caption")!.range
                let selector = chapter.selector(for: caption)!
                let marked = layout.selectionRects(for: caption, onPage: 0)
                precondition(!marked.isEmpty && marked.allSatisfy { !$0.intersects(float.rect) })
                appearance.textSize = 140
                let resized = try ReaderEPUBLayout(package: book, chapter: chapter,
                    configuration: .init(viewport: CGSize(width: 275, height: 285), appearance: appearance))
                let page = resized.pageIndex(forSelector: selector)!
                precondition(resized.visibleText(onPage: page).contains("The caption"))
                precondition(chapter.logicalRange(for: selector) == caption)
                appearance.textSize = 100
            }

            let bitmap = CGContext(data: nil, width: Int(viewport.width), height: Int(viewport.height), bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            bitmap.translateBy(x: 0, y: viewport.height)
            bitmap.scaleBy(x: 1, y: -1)
            layout.draw(page: 0, in: bitmap)
            let bytes = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            let pixel = Int(center.y) * bitmap.bytesPerRow + Int(center.x) * 4
            precondition(bytes[pixel] > 170 && bytes[pixel + 1] > 125 && bytes[pixel + 2] < 100)
        }

        let introduction = (1...6).map { "<p>Line \($0) before the image.</p>" }.joined()
        let boundaryURL = try makeEPUB(in: root, name: "Float at a page boundary", chapterMarkup: """
            <html><body>\(introduction)
              <p><img style="float:left" src="cover.png"/>Text after the postponed illustration.</p>
              <p>\(prose)</p>
            </body></html>
            """)
        let boundaryBook = try ReaderEPUBPackage(file: boundaryURL)
        let chapter = try boundaryBook.chapter(at: 0)
        let boundary = try ReaderEPUBLayout(package: boundaryBook, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 350, height: 260), appearance: appearance))
        precondition(boundary.pages[0].floatingImages.isEmpty)
        precondition(boundary.pages[1].floatingImages.count == 1)
        precondition(boundary.visibleText(onPage: 1).contains("Text after the postponed illustration."))
        precondition(boundary.pages.indices.map { boundary.visibleText(onPage: $0) }.joined() == chapter.text.string)

        let spreadURL = try makeEPUB(in: root, name: "Opposite floats in columns", chapterMarkup: """
            <html><body><p><img style="float:left;width:62px" src="cover.png"/>
            <img style="float:right;width:58px" src="cover.png"/>\(prose)</p></body></html>
            """)
        let spreadBook = try ReaderEPUBPackage(file: spreadURL)
        let spreadChapter = try spreadBook.chapter(at: 0)
        appearance.columns = .double
        let spread = try ReaderEPUBLayout(package: spreadBook, chapter: spreadChapter,
            configuration: .init(viewport: CGSize(width: 660, height: 330), appearance: appearance))
        let first = spread.pages[0]
        precondition(first.columns.count == 2 && first.floatingImages.count == 2)
        let leftImage = first.floatingImages[0]
        let rightImage = first.floatingImages[1]
        precondition(first.columns[0].bounds.contains(leftImage.rect) && first.columns[0].bounds.contains(rightImage.rect))
        let between = first.columns[0].lines.filter {
            (max(leftImage.rect.minY, rightImage.rect.minY)..<min(leftImage.rect.maxY, rightImage.rect.maxY)).contains($0.baseline.y)
                && $0.bounds.width > 2
        }
        precondition(!between.isEmpty && between.allSatisfy {
            $0.bounds.minX >= leftImage.exclusion.maxX - 0.5 && $0.bounds.maxX <= rightImage.rect.minX + 0.5
        })
        precondition(first.columns[1].lines.contains { $0.bounds.width > first.columns[1].bounds.width * 0.8 })
        precondition(spread.pages.indices.map { spread.visibleText(onPage: $0) }.joined() == spreadChapter.text.string)
        print("Native EPUB left and right image wraps, double columns, bitmap drawing, caption anchors, and deferred pagination passed")
    }

    private static func checkNativeEPUBFloatingFigures(in root: URL) throws {
        let prose = String(repeating: "Words wrap beside the image and continue below the group. ", count: 16)
        let introduction = (1...8).map { "<p>Line \($0) before the figure.</p>" }.joined()
        func markup(side: String, before: String) -> String {
            """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>\(before)
            <figure style="float:\(side);width:114px">
              <a href="#following"><img src="cover.png"/></a><img src="cover.png"/>
              <figcaption id="label"><em>Paired atlas</em> <a href="#following">see notes</a>.</figcaption>
            </figure>
            <p id="following">\(prose)</p>
            </body></html>
            """
        }
        let url = try makeEPUB(in: root, name: "Floating figure groups", chapterMarkup: markup(side: "left", before: ""),
                               notesMarkup: markup(side: "inline-end", before: introduction), notesLinear: true)
        let book = try ReaderEPUBPackage(file: url)
        let viewport = CGSize(width: 400, height: 504)
        let appearance = ReaderWebAppearance(columns: .single)
        for section in 0...1 {
            let chapter = try book.chapter(at: section)
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: viewport, appearance: appearance))
            let range = chapter.element(withFragment: "label")!.range
            let selector = chapter.selector(for: range)!
            let index = layout.pageIndex(forSelector: selector)!
            precondition(index == section, "The right figure should move to the next page as a unit")
            let page = layout.pages[index]
            precondition(page.floatingImages.count == 2 && layout.pages.flatMap(\.floatingImages).count == 2)
            let first = page.floatingImages[0]
            let last = page.floatingImages[1]
            precondition(first.exclusion == last.exclusion && first.rect.maxY < last.rect.minY)
            precondition(abs(last.rect.height / last.rect.width - 2) < 0.001)
            let body = page.columns[0]
            let beside = body.lines.filter { $0.baseline.y < last.exclusion.maxY && $0.bounds.width > 2 }
            precondition(beside.count > 2 && beside.allSatisfy {
                section == 0 ? $0.bounds.minX >= first.exclusion.maxX - 0.5 : $0.bounds.maxX <= first.rect.minX + 0.5
            }, "Text should wrap beside the entire figure")
            precondition(body.lines.contains { $0.bounds.minY >= last.exclusion.maxY && $0.bounds.width > body.bounds.width * 0.8 })
            let highlighted = layout.selectionRects(for: range, onPage: index)
            precondition(!highlighted.isEmpty && highlighted.allSatisfy {
                last.exclusion.contains($0) && $0.minY >= last.rect.maxY
            }, "The caption should have one visible selection below the images")
            let label = highlighted[0]
            let hit = layout.hit(at: CGPoint(x: label.midX, y: label.midY), onPage: index)!
            precondition(range.contains(hit.logicalOffset) && chapter.logicalRange(for: selector) == range)
            let caret = layout.selectionCaret(at: range.lowerBound, edge: .start, onPage: index)!
            precondition(last.exclusion.insetBy(dx: -1, dy: 0).contains(caret.bar))
            let imagePoint = CGPoint(x: first.rect.midX, y: first.rect.midY)
            let target = ReaderEPUBReference(path: section == 0 ? "chapter.xhtml" : "notes.xhtml", fragment: "following")
            precondition(layout.hit(at: imagePoint, onPage: index) == nil)
            precondition(layout.graphicalLink(at: imagePoint, onPage: index) == .book(target))
            precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)

            var larger = appearance
            larger.textSize = 140
            let resized = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: CGSize(width: 320, height: 400), appearance: larger))
            let newPage = resized.pageIndex(forSelector: selector)!
            precondition(resized.pages[newPage].floatingImages.count == 2)
            precondition(resized.visibleText(onPage: newPage).contains("Paired atlas see notes."))
            precondition(!resized.selectionRects(for: range, onPage: newPage).isEmpty)
        }
        print("Native EPUB floating figure groups preserved wrap, page boundaries, captions, linked images and resized anchors")
    }

    private static func checkNativeEPUBDelayedImageDimensions(in root: URL) throws {
        let before = (1...14).map { "<p>Introduction \($0). \(String(repeating: "The preceding text holds its place. ", count: 6))</p>" }.joined()
        let after = (1...12).map { "<p id=\"target\($0)\">Unique navigation destination \($0). \(String(repeating: "Nearby text continues to the next page. ", count: 5))</p>" }.joined()
        let url = try makeEPUB(in: root, name: "Delayed EPUB illustrations", chapterMarkup: """
            <html><body>\(before)
              <table><tr><th>Label</th><th>Value</th></tr><tr><td>Earlier table</td><td>47</td></tr></table>
              <figure style="float:right;width:110px"><img src="cover.png"/><img src="cover.png"/>
                <figcaption id="label">Delayed atlas caption.</figcaption>
              </figure>\(after)
            </body></html>
            """, notesMarkup: """
            <html><body><p><img src="cover.png" width="80" height="160" style="float:left" alt="Missing atlas"/>
              A declared reserve holds the image space.</p></body></html>
            """, notesLinear: true)
        let package = try ReaderEPUBPackage(file: url)
        let chapter = try package.chapter(at: 0)
        let config = ReaderEPUBLayout.Configuration(viewport: CGSize(width: 400, height: 370), appearance: .init(columns: .single))
        let images = ReaderEPUBLayout.reflowImages(in: chapter)
        precondition(images.map(\.path) == ["cover.png"])
        let pending = try ReaderEPUBLayout(package: package, chapter: chapter, configuration: config,
                                           imageDimensions: ["cover.png": .pending])
        let caption = chapter.element(withFragment: "label")!.range
        let savedCaption = chapter.selector(for: caption)!
        let beforePage = pending.pageIndex(forSelector: savedCaption)!
        precondition(pending.pages.flatMap(\.floatingImages).isEmpty && beforePage > 2)
        precondition(!pending.selectionRects(for: caption, onPage: beforePage).isEmpty)

        let measured = try ReaderEPUBLayout.measureImages(images, in: package)
        precondition(measured == ["cover.png": .measured(CGSize(width: 80, height: 160))])
        let updated = try pending.updatingImageDimensions(measured)
        let eager = try ReaderEPUBLayout(package: package, chapter: chapter, configuration: config)
        precondition(updated.pages.map(\.layoutRange) == eager.pages.map(\.layoutRange))
        precondition(updated.pages.map { $0.floatingImages.map(\.rect) } == eager.pages.map { $0.floatingImages.map(\.rect) })
        precondition(updated.pages.filter { $0.table != nil }.count == 1)
        precondition(updated.pages.prefix(beforePage - 1).map(\.layoutRange) == pending.pages.prefix(beforePage - 1).map(\.layoutRange))
        let captionPage = updated.pageIndex(forSelector: savedCaption)!
        precondition(updated.pages[captionPage].floatingImages.count == 2)
        precondition(!updated.selectionRects(for: caption, onPage: captionPage).isEmpty)
        precondition(chapter.logicalRange(for: savedCaption) == caption)
        let later = (1...12).map { chapter.element(withFragment: "target\($0)")!.range.lowerBound }
        let moved = later.filter { pending.pageIndex(forLogicalOffset: $0) != updated.pageIndex(forLogicalOffset: $0) }
        precondition(!moved.isEmpty, "The late image must change the page of at least one subsequent destination")
        for offset in moved {
            let active = chapter.selector(for: offset..<offset)!
            let destination = updated.pageIndex(forSelector: active)!
            precondition(updated.logicalRange(onPage: destination)?.contains(offset) == true)
        }

        let notes = try package.chapter(at: 1)
        let declared = try ReaderEPUBLayout(package: package, chapter: notes, configuration: config,
                                            imageDimensions: ["cover.png": .pending])
        let placed = declared.pages[0].floatingImages[0].rect
        precondition(placed.size == CGSize(width: 80, height: 160))
        let finished = try declared.updatingImageDimensions(measured)
        precondition(finished.pages[0].floatingImages[0].rect == placed)
        let missing = try declared.updatingImageDimensions(["cover.png": .unavailable])
        precondition(missing.pages[0].floatingImages.isEmpty && missing.accessibilityText(onPage: 0).contains("Missing atlas"))
        print("Native EPUB late dimensions retained the page prefix, repaginated image groups, and restored caption and chapter anchors")
    }

    private static func checkNativeEPUBSpanningImages(in root: URL) throws {
        let before = String(repeating: "Reading order starts with this paragraph before the illustration. ", count: 7)
        let after = String(repeating: "The following paragraph continues in columns after the figure. ", count: 14)
        let captionText = "A full-width atlas caption remains attached to its illustration and retains its original position."
        let longer = String(repeating: "A long atlas caption can continue on the following page. ", count: 40)
        let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><link rel="stylesheet" href="layout.css"/></head><body>
            <p id="before">\(before)</p>
            <figure class="span"><a href="#after"><img src="cover.png" alt="Atlas"/></a>
            <figcaption id="caption">\(captionText)</figcaption></figure>
            <p id="after">\(after)</p></body></html>
            """
        let continuation = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
            <figure><img src="cover.png"/><figcaption id="long">\(longer)Final caption words.</figcaption></figure>
            <p id="beyond">\(after)</p></body></html>
            """
        let name = "Native spanning illustrations"
        _ = try makeEPUB(in: root, name: name, chapterMarkup: markup, notesMarkup: continuation, notesLinear: true,
                         stylesheet: "figure.span { column-span: all; } .span img { width: 100%; }")
        let staging = root.appending(path: name)
        let wide = CGContext(data: nil, width: 750, height: 225, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        wide.setFillColor(red: 0.15, green: 0.42, blue: 0.72, alpha: 1)
        wide.fill(CGRect(x: 0, y: 0, width: 750, height: 225))
        let png = CGImageDestinationCreateWithURL(staging.appending(path: "cover.png") as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(png, wide.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(png))
        let url = root.appending(path: "Wide figure.epub")
        try zipEPUB(url, source: staging, entries: ["META-INF/container.xml", "book.opf", "nav.xhtml", "cover.png",
                                                    "chapter.xhtml", "notes.xhtml", "layout.css"])
        let book = try ReaderEPUBPackage(file: url)
        let chapter = try book.chapter(at: 0)
        let appearance = ReaderWebAppearance(columns: .double)
        let viewport = CGSize(width: 660, height: 540)
        let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: .init(viewport: viewport, appearance: appearance))
        precondition(layout.pages.flatMap(\.spanningImages).count == 1 && layout.pages[0].spanningImages.count == 1)
        let first = layout.pages[0]
        let image = first.spanningImages[0]
        let leading = first.columns.filter { $0.lines.allSatisfy { $0.bounds.maxY <= image.rect.minY } }
        precondition(leading.count == 2 && image.rect.width > leading[0].bounds.width * 2)
        precondition(abs(image.rect.height / image.rect.width - 0.3) < 0.001)
        let caption = chapter.element(withFragment: "caption")!.range
        let selector = chapter.selector(for: caption)!
        let captionRects = layout.selectionRects(for: caption, onPage: 0)
        precondition(captionRects.contains { $0.width > image.rect.width * 0.6 && $0.minY > image.rect.maxY })
        let afterOffset = chapter.element(withFragment: "after")!.range.lowerBound
        precondition(layout.pageIndex(forLogicalOffset: afterOffset) == 0)
        let afterRects = layout.selectionRects(for: afterOffset..<(afterOffset + 25), onPage: 0)
        precondition(afterRects.first.map { $0.minY > captionRects.map(\.maxY).max()! && $0.minX < image.rect.midX } == true)
        let captionBottom = captionRects.map(\.maxY).max()!
        let lowerColumns = first.columns.filter { $0.bounds.minY > captionBottom }
        precondition(lowerColumns.count == 2 && abs(lowerColumns[0].lines[0].baseline.y - lowerColumns[1].lines[0].baseline.y) < 0.5)
        let center = CGPoint(x: image.rect.midX, y: image.rect.midY)
        precondition(layout.graphicalLink(at: center, onPage: 0) == .book(.init(path: "chapter.xhtml", fragment: "after")))
        precondition(layout.hit(at: center, onPage: 0) == nil)
        precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)

        let tight = try ReaderEPUBLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 660, height: 485), appearance: appearance))
        precondition(tight.pages[0].spanningImages.count == 1)
        precondition(tight.pageIndex(forLogicalOffset: afterOffset) == 1)
        precondition(tight.visibleText(onPage: 1).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("The following paragraph"))
        precondition(tight.selectionRects(for: afterOffset..<(afterOffset + 3), onPage: 1).first?.width ?? 0 > 12)

        let bitmap = CGContext(data: nil, width: Int(viewport.width), height: Int(viewport.height), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        bitmap.translateBy(x: 0, y: viewport.height)
        bitmap.scaleBy(x: 1, y: -1)
        layout.draw(page: 0, in: bitmap)
        let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
        let pixel = Int(center.y) * bitmap.bytesPerRow + Int(center.x) * 4
        precondition(pixels[pixel] < 65 && pixels[pixel + 1] > 80 && pixels[pixel + 2] > 145)

        var narrow = appearance
        narrow.textSize = 145
        let single = try ReaderEPUBLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 310, height: 365), appearance: narrow))
        precondition(single.pages.flatMap(\.spanningImages).isEmpty)
        let restored = single.pageIndex(forSelector: selector)!
        precondition(single.visibleText(onPage: restored).contains("A full-width atlas caption"))
        precondition(chapter.logicalRange(for: selector) == caption)

        let long = try book.chapter(at: 1)
        let shortPages = try ReaderEPUBLayout(package: book, chapter: long,
            configuration: .init(viewport: CGSize(width: 590, height: 220), appearance: appearance))
        precondition(shortPages.pages.flatMap(\.spanningImages).count == 1 && shortPages.pages[0].spanningImages.count == 1)
        precondition(shortPages.visibleText(onPage: 0).hasPrefix("A long atlas caption"))
        precondition(shortPages.pages[1].columns[0].bounds.width > 400)
        precondition(shortPages.pages.indices.map { shortPages.visibleText(onPage: $0) }.joined() == long.text.string)
        let endOffset = long.element(withFragment: "beyond")!.range.lowerBound
        let following = shortPages.pageIndex(forLogicalOffset: endOffset)!
        precondition(shortPages.visibleText(onPage: following).contains("The following paragraph"))
        print("Native EPUB spanning illustrations, balanced columns, caption continuation, linked bitmap and single-column anchors passed")
    }

    private static func checkNativeEPUBImageAlternatives(in root: URL) throws {
        let long = String(repeating: "Missing image detail \u{1f30a} bridge across the river and mountains. ", count: 16)
            .trimmingCharacters(in: .whitespaces)
        let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml"><body>
            <p id="inline">Before <a href="#tail"><img src="missing.png" alt="Bridge g̈"/></a> after.</p>
            <figure><img src="unavailable.png" alt="\(long)"/><figcaption id="caption">Caption landmark.</figcaption></figure>
            <p id="tail">After the illustration.</p>
            <p><img src="cover.png" alt="Existing image label"/><img src="decoration.png" alt=""/>
            <img src="suppressed.png" style="display:none" alt="Hidden image label"/></p>
            </body></html>
            """
        let url = try makeEPUB(in: root, name: "Missing illustration alternatives", chapterMarkup: markup)
        let book = try ReaderEPUBPackage(file: url)
        let chapter = try book.chapter(at: 0)
        let appearance = ReaderWebAppearance(theme: .dark, columns: .single)
        let large = try ReaderEPUBLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 360, height: 320), appearance: appearance))
        let original = large.pages.indices.map { large.visibleText(onPage: $0) }.joined()
        precondition(original == chapter.text.string && !original.contains("Bridge g̈"))
        let audible = large.pages.indices.map { large.accessibilityText(onPage: $0) }.joined()
        precondition(audible.contains("Before Bridge g̈ after."))
        precondition(audible.components(separatedBy: long).count == 2)
        precondition(!audible.contains("Existing image label") && !audible.contains("Hidden image label"))

        let line = large.pages[0].columns[0].lines[0]
        let target = ReaderEPUBChapter.Link.book(.init(path: "chapter.xhtml", fragment: "tail"))
        var linked: [CGPoint] = []
        for x in stride(from: line.bounds.minX + 1, to: line.bounds.maxX - 1, by: 1) {
            let point = CGPoint(x: x, y: line.bounds.midY)
            if large.graphicalLink(at: point, onPage: 0) == target { linked.append(point) }
        }
        precondition(linked.count > 8)
        let middle = linked[linked.count / 2]
        precondition(large.hit(at: middle, onPage: 0) == nil)
        let inline = chapter.element(withFragment: "inline")!.range
        let selections = large.selectionRects(for: inline, onPage: 0)
        precondition(!selections.isEmpty && selections.allSatisfy { !$0.contains(middle) })
        let selected = (chapter.text.string as NSString).substring(with: NSRange(inline))
        precondition(selected == "Before after.")
        let after = (chapter.text.string as NSString).range(of: "after.")
        let afterRect = large.selectionRects(for: after.location..<NSMaxRange(after), onPage: 0).first!
        let hit = large.hit(at: CGPoint(x: afterRect.midX, y: afterRect.midY), onPage: 0)!
        precondition((after.location...NSMaxRange(after)).contains(hit.logicalOffset))

        let caption = chapter.element(withFragment: "caption")!.range
        let cfi = chapter.selector(for: caption)!
        var larger = appearance
        larger.textSize = 145
        let narrow = try ReaderEPUBLayout(package: book, chapter: chapter,
            configuration: .init(viewport: CGSize(width: 228, height: 235), appearance: larger))
        let captionPage = narrow.pageIndex(forSelector: cfi)!
        precondition(captionPage > 1 && narrow.visibleText(onPage: captionPage).contains("Caption"))
        precondition(chapter.logicalRange(for: cfi) == caption)
        precondition(narrow.pages.indices.map { narrow.accessibilityText(onPage: $0) }.joined() == audible)

        let altOnly = "缺图 g̈🌊"
        let damaged = try makeEPUB(in: root, name: "Unreadable image alternative", damagedCover: true, chapterMarkup: """
            <html><head><style>body { writing-mode: vertical-rl; }</style></head>
            <body><p><img src="cover.png" alt="\(altOnly)"/></p></body></html>
            """)
        let damagedBook = try ReaderEPUBPackage(file: damaged)
        let damagedChapter = try damagedBook.chapter(at: 0)
        let vertical = try ReaderEPUBLayout(package: damagedBook, chapter: damagedChapter,
            configuration: .init(viewport: CGSize(width: 280, height: 260), appearance: appearance))
        precondition(vertical.writingMode == .verticalRightToLeft && vertical.visibleText(onPage: 0).isEmpty)
        precondition(vertical.accessibilityText(onPage: 0) == altOnly)
        let bitmap = CGContext(data: nil, width: 280, height: 260, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        bitmap.translateBy(x: 0, y: 260)
        bitmap.scaleBy(x: 1, y: -1)
        vertical.draw(page: 0, in: bitmap)
        let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
        precondition((0..<260).contains { y in (0..<280).contains { x in pixels[y * bitmap.bytesPerRow + x * 4] > 170 } })
        print("Native EPUB missing illustration alternatives, linked fallback, source selections and CFI, multi-page text, and vertical bitmap passed")
    }

    private static func checkNativeEPUBFonts(in root: URL) throws {
        let source = root.appending(path: "Embedded Font Sources")
        for folder in ["META-INF", "OPS/styles/nested", "OPS/fonts"] {
            try FileManager.default.createDirectory(at: source.appending(path: folder), withIntermediateDirectories: true)
        }
        func write(_ string: String, to path: String) throws { try Data(string.utf8).write(to: source.appending(path: path)) }
        try write("application/epub+zip", to: "mimetype")
        try write("""
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
              <rootfiles><rootfile full-path="OPS/book.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """, to: "META-INF/container.xml")
        try write("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="primary">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="decoy">urn:uuid:ffffffff-ffff-ffff-ffff-ffffffffffff</dc:identifier>
                <dc:identifier id="primary">urn:uuid:e52a5ab8-63b9-45fd-
                   8782-3d49e4a639d6</dc:identifier><dc:language>en</dc:language>
                <dc:title>Embedded Font Test</dc:title>
              </metadata>
              <manifest>
                <item id="chapter" href="chapter.xhtml" media-type="application/xhtml+xml"/>
                <item id="css" href="styles/book.css" media-type="text/css"/>
                <item id="faces" href="styles/nested/font%3B%20faces.css" media-type="text/css"/>
                <item id="print" href="styles/print.css" media-type="text/css"/>
                <item id="broken" href="fonts/broken.ttf" media-type="font/ttf"/>
                <item id="regular" href="fonts/regular%20face.ttf" media-type="font/ttf"/>
                <item id="bold" href="fonts/bold.ttc" media-type="font/collection"/>
                <item id="italic" href="fonts/italic.ttc" media-type="font/collection"/>
              </manifest><spine><itemref idref="chapter"/></spine>
            </package>
            """, to: "OPS/book.opf")
        try write("""
            <html xmlns="http://www.w3.org/1999/xhtml"><head><link rel="stylesheet" href="styles/book.css"/></head>
              <body><p id="regular">Body text.</p><p><strong id="bold">Bold text.</strong></p>
              <p><em id="italic">Italic text.</em></p></body></html>
            """, to: "OPS/chapter.xhtml")
        let stylesheet = """
            @charset "UTF-8";
            @import url("https://example.invalid/remote.css");
            @import url("../../../escape.css");
            @import "nested/font; faces.css" only screen;
            @import url("print.css") print;
            body { font-family: 'Novel, Body', serif; }
            @import url("print.css");
            """
        try write(stylesheet, to: "OPS/styles/book.css")
        try write("""
            @import url("../book.css");
            @font-face { font-family: 'Novel, Body'; src: url(https://example.invalid/x.ttf), url('../../fonts/broken.ttf'), url('../../fonts/regular%20face.ttf') format('truetype'); }
            @font-face { font-family: 'Novel, Body'; font-weight: 700; src: url('../../fonts/bold.ttc'); }
            @font-face { font-family: 'Novel, Body'; font-style: italic; src: url('../../fonts/italic.ttc'); }
            body { font-family: Georgia; font-size: 20px; }
            """, to: "OPS/styles/nested/font; faces.css")
        try write("body { font-family: monospace !important; font-size: 40px !important; }", to: "OPS/styles/print.css")
        try write("Invalid font bytes", to: "OPS/fonts/broken.ttf")
        try write("""
            <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container" xmlns:x="http://www.w3.org/2001/04/xmlenc#">
              <x:EncryptedData><x:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
                <x:CipherData><x:CipherReference URI="OPS/fonts/bold.ttc"/></x:CipherData></x:EncryptedData>
              <x:EncryptedData><x:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/>
                <x:CipherData><x:CipherReference URI="OPS/fonts/italic.ttc"/></x:CipherData></x:EncryptedData>
            </encryption>
            """, to: "META-INF/encryption.xml")

        let installed = URL(fileURLWithPath: "/System/Library/Fonts", isDirectory: true)
        let regular = try Data(contentsOf: installed.appending(path: "Monaco.ttf"))
        let bold = try Data(contentsOf: installed.appending(path: "Menlo.ttc"))
        let italic = try Data(contentsOf: installed.appending(path: "Courier.ttc"))
        let identifier = "urn:uuid:e52a5ab8-63b9-45fd-8782-3d49e4a639d6"
        let idpfKey = Array(Insecure.SHA1.hash(data: Data(identifier.utf8)))
        let adobeKey: [UInt8] = [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]
        func store(_ original: Data, at path: String, key: [UInt8], count: Int) throws {
            var bytes = original
            for index in 0..<count { bytes[index] ^= key[index % key.count] }
            try bytes.write(to: source.appending(path: path))
        }
        try regular.write(to: source.appending(path: "OPS/fonts/regular face.ttf"))
        try store(bold, at: "OPS/fonts/bold.ttc", key: idpfKey, count: 1040)
        try store(italic, at: "OPS/fonts/italic.ttc", key: adobeKey, count: 1024)
        let file = root.appending(path: "Embedded Font Test.epub")
        try zipEPUB(file, source: source, entries: ["META-INF/container.xml", "META-INF/encryption.xml", "OPS/book.opf",
            "OPS/styles/book.css", "OPS/styles/nested/font; faces.css", "OPS/styles/print.css", "OPS/chapter.xhtml",
            "OPS/fonts/broken.ttf", "OPS/fonts/regular face.ttf", "OPS/fonts/bold.ttc", "OPS/fonts/italic.ttc"])

        let book = try ReaderEPUBPackage(file: file)
        let chapter = try book.chapter(at: 0)
        for (path, original) in [("OPS/fonts/regular face.ttf", regular), ("OPS/fonts/bold.ttc", bold), ("OPS/fonts/italic.ttc", italic)] {
            let reference = ReaderEPUBReference(path: path)
            let decoded = try book.fontData(for: reference, limit: ReaderEPUBArchive.resourceLimit)
            precondition(decoded == original)
        }
        let size = CGSize(width: 360, height: 480)
        var appearance = ReaderWebAppearance(columns: .single)
        func layout(_ publication: ReaderEPUBPackage, _ chapter: ReaderEPUBChapter) throws -> ReaderEPUBLayout {
            try ReaderEPUBLayout(package: publication, chapter: chapter, configuration: .init(viewport: size, appearance: appearance))
        }
        let fontAttribute = NSAttributedString.Key(kCTFontAttributeName as String)
        let css = ReaderEPUBCSS(chapter: chapter, publication: book)
        precondition(css.fontFaces.count == 3)
        func fonts() throws -> [CTFont] {
            let typography = try ReaderEPUBTypography(chapter: chapter, stylesheet: css, appearance: appearance, publication: book)
            return ["regular", "bold", "italic"].map { id in
                let offset = chapter.element(withFragment: id)!.range.lowerBound
                return typography.attributed.attribute(fontAttribute, at: offset, effectiveRange: nil) as! CTFont
            }
        }
        func families(_ fonts: [CTFont]) -> [String] { fonts.map { CTFontCopyFamilyName($0) as String } }
        func textWidth(_ text: String, in font: CTFont) -> CGFloat {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [fontAttribute: font]))
            return CTLineGetTypographicBounds(line, nil, nil, nil)
        }
        func firstLineWidth(_ layout: ReaderEPUBLayout) -> CGFloat { layout.pages[0].columns[0].lines[0].bounds.width }
        let published = try fonts()
        precondition(families(published) == ["Monaco", "Menlo", "Courier"], "Embedded faces: \(families(published))")
        precondition(CTFontGetSize(published[0]) == 20)
        precondition(CTFontGetSymbolicTraits(published[1]).contains(.boldTrait) && CTFontGetSymbolicTraits(published[2]).contains(.italicTrait))
        let publishedWidth = try firstLineWidth(layout(book, chapter))
        precondition(abs(publishedWidth - textWidth("Body text.", in: published[0])) < 0.1)
        appearance.font = .sansSerif
        let overridden = try fonts()
        let overriddenWidth = try firstLineWidth(layout(book, chapter))
        precondition(families(overridden) == Array(repeating: "Helvetica Neue", count: 3))
        precondition(abs(overriddenWidth - textWidth("Body text.", in: overridden[0])) < 0.1 && abs(overriddenWidth - publishedWidth) > 1)
        appearance.restorePublicationTypography()
        let restored = try fonts()
        precondition(families(restored) == families(published))

        let other = try ReaderEPUBPackage(file: makeEPUB(in: root, name: "Missing Book Fonts", chapterMarkup:
            "<html><head><link rel=\"stylesheet\" href=\"styles/book.css\"/></head><body>Fallback text.</body></html>",
            stylesheet: stylesheet, stylesheetPath: "styles/book.css"))
        let fallback = try firstLineWidth(layout(other, other.chapter(at: 0)))
        let georgia = CTFontCreateWithName("Georgia" as CFString, 18, nil)
        precondition(abs(fallback - textWidth("Fallback text.", in: georgia)) < 0.1)
        print("Native EPUB embedded fonts, nested CSS imports, cascade order, print exclusion, IDPF and Adobe obfuscation passed")
    }

    private static func checkNativeKF8Fonts(in root: URL) throws {
        let fontPath = URL(fileURLWithPath: "/System/Library/Fonts/Monaco.ttf")
        let original = try Data(contentsOf: fontPath)
        func record(key: [UInt8]) -> Data {
            var record = Data("FONT".utf8)
            for field in [original.count, key.isEmpty ? 0 : 2, 24 + key.count, key.count, 24] {
                withUnsafeBytes(of: UInt32(field).bigEndian) { record.append(contentsOf: $0) }
            }
            record.append(contentsOf: key)
            var payload = original
            if !key.isEmpty {
                let prefix = key.count == 16 ? 1024 : 1040
                for index in 0..<prefix { payload[index] ^= key[index % key.count] }
            }
            record.append(payload)
            return record
        }
        for key in [[], Array(UInt8(1)...16), Array(UInt8(1)...20)] {
            let decoded = try ReaderKF8Publication.decodeFontRecord(record(key: key), limit: original.count)
            precondition(decoded == original)
        }
        do {
            _ = try ReaderKF8Publication.decodeFontRecord(record(key: []), limit: original.count - 1)
            preconditionFailure("KF8 font ignored the expanded limit")
        } catch ReaderFailure.publicationResourceLimit {}
        var truncatedKey = record(key: Array(UInt8(1)...20))
        truncatedKey[19] = 21
        do {
            _ = try ReaderKF8Publication.decodeFontRecord(truncatedKey, limit: original.count)
            preconditionFailure("KF8 font key extended into the payload")
        } catch ReaderFailure.damagedKindleBook {}
        print("Native KF8 FONT plain records, both obfuscation prefixes, and resource bounds passed")

        guard let converter = ProcessInfo.processInfo.environment["SYNOMANCER_READER_EBOOK_CONVERT"] else { return }
        let name = "KF8 Font Source"
        _ = try makeEPUB(in: root, name: name, chapterMarkup: """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><link rel="stylesheet" href="layout.css"/></head>
              <body><p>Native embedded Kindle font.</p></body></html>
            """, stylesheet: """
            @font-face { font-family: 'Kindle Fixture'; src: url('book.ttf'); }
            body { font-family: 'Kindle Fixture', serif; }
            """)
        let staging = root.appending(path: name)
        let opf = staging.appending(path: "book.opf")
        let manifest = try String(contentsOf: opf, encoding: .utf8).replacingOccurrences(of: "</manifest>", with:
            #"<item id="font" href="book.ttf" media-type="font/ttf"/></manifest>"#)
        try manifest.write(to: opf, atomically: true, encoding: .utf8)
        try original.write(to: staging.appending(path: "book.ttf"))
        let source = root.appending(path: "KF8 Font Fixture.epub")
        try zipEPUB(source, source: staging, entries: ["META-INF/container.xml", "book.opf", "nav.xhtml", "cover.png", "chapter.xhtml", "layout.css", "book.ttf"])

        for (suffix, options) in [("azw3", []), ("mobi", ["--mobi-file-type", "both"])] {
            let file = source.deletingPathExtension().appendingPathExtension(suffix)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: converter)
            process.arguments = [source.path, file.path] + options
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)

            let book = try ReaderKF8ReflowPublication(file: file)
            let passage = "Native embedded Kindle font."
            let chapters = try book.spine.indices.map { try book.chapter(at: $0) }
            let chapter = chapters.first { $0.text.string.contains(passage) }!
            let css = ReaderEPUBCSS(chapter: chapter, publication: book)
            let reference = css.fontFaces.flatMap(\.sources).first!
            let decoded = try book.fontData(for: reference, limit: original.count)
            precondition(decoded == original && reference.path.hasPrefix("kindle:embed:"))
            let config = ReaderEPUBLayout.Configuration(viewport: CGSize(width: 430, height: 510), appearance: .init(columns: .single))
            let typography = try ReaderEPUBTypography(chapter: chapter, stylesheet: css, appearance: config.appearance, publication: book)
            let offset = (chapter.text.string as NSString).range(of: passage).location
            let attribute = NSAttributedString.Key(kCTFontAttributeName as String)
            let selected = typography.attributed.attribute(attribute, at: offset, effectiveRange: nil) as! CTFont
            precondition(CTFontCopyFamilyName(selected) as String == "Monaco")
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: config)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: passage, attributes: [attribute: selected]))
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let destination = layout.pageIndex(forLogicalOffset: offset)!
            let rect = layout.selectionRects(for: offset..<(offset + passage.utf16.count), onPage: destination).first!
            precondition(abs(rect.width - width) < 0.1)
        }
        print("Calibre AZW3 and mixed MOBI decoded compressed FONT records and rendered the embedded face")
    }

    private static func checkNativeEPUBMath(in root: URL) throws {
        let namespace = "http://www.w3.org/1998/Math/MathML"
        let rows = (1...14).map { row in
            "<mtr>" + (1...14).map { column in "<mtd><mtext>R\(row)C\(column)</mtext></mtd>" }.joined() + "</mtr>"
        }.joined()
        let markup = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <p id="sentence">Before <math xmlns="\(namespace)" id="script"><msubsup><mi>x</mi><mi>i</mi><mn>2</mn></msubsup></math>
            after the power and <math xmlns="\(namespace)" id="frac"><mfrac><mn>35</mn><mn>79</mn></mfrac></math> after the fraction.</p>
          <math xmlns="\(namespace)" id="root" display="block" alttext="Square root of a plus b"><msqrt><mrow><mi>a</mi><mo>+</mo><mi>b</mi></mrow></msqrt></math>
          <math xmlns="\(namespace)" id="matrix" display="block"><mtable><mtr><mtd><mn>1</mn></mtd><mtd><mo>−</mo><mn>2</mn></mtd></mtr>
            <mtr><mtd><mn>3</mn></mtd><mtd><mn>4</mn></mtd></mtr></mtable></math>
          <p><img id="diagram" role="math" src="cover.png" alt="Formula diagram"/>
            <math xmlns="\(namespace)" id="static" alttext="Static formula" altimg="cover.png"><menclose><mi>n</mi></menclose></math>
            <math xmlns="\(namespace)" id="alt" alttext="Accessible substitute"><mphantom><mi>n</mi></mphantom></math>
            <math xmlns="\(namespace)" id="unknown"><mphantom><mi>q</mi></mphantom></math></p>
          <math xmlns="\(namespace)" id="large" display="block"><mtable>\(rows)</mtable></math>
          <p id="end">Readable paragraph after the formula.</p>
        </body></html>
        """
        let url = try makeEPUB(in: root, name: "MathML fixture", chapterMarkup: markup)
        let package = try ReaderEPUBPackage(file: url)
        let chapter = try package.chapter(at: 0)
        let ids = ["script", "frac", "root", "matrix", "diagram", "static", "alt", "unknown", "large"]
        precondition(chapter.formulas.count == ids.count)
        let plain = chapter.text.string as NSString
        func range(_ id: String) -> Range<Int> { chapter.element(withFragment: id)!.range }
        func excerpt(_ id: String) -> String { plain.substring(with: NSRange(range(id))) }
        precondition(excerpt("script") == "x_(i)^(2)" && excerpt("frac") == "(35)/(79)")
        precondition(excerpt("root") == "Square root of a plus b" && excerpt("matrix") == "[[1, −2]; [3, 4]]")
        precondition(excerpt("diagram") == "Formula diagram" && excerpt("static") == "Static formula")
        precondition(excerpt("alt") == "Accessible substitute" && excerpt("unknown") == String(localized: "Formula"))
        precondition(excerpt("large").contains("R14C14"))
        for id in ids {
            guard let selector = chapter.selector(for: range(id)), let parsed = ReaderEPUBCFI(selector) else {
                preconditionFailure("No whole-formula CFI for \(id)")
            }
            precondition(parsed.start.offset != nil && parsed.end?.offset != nil)
            precondition(parsed.start.affinity == nil && parsed.end?.affinity == nil)
            precondition(chapter.logicalRange(for: selector) == range(id), "Formula CFI failed to round-trip for \(id)")
            precondition(chapter.offset(for: ReaderEPUBReference(path: "chapter.xhtml", fragment: id)) == range(id).lowerBound)
        }
        let sentence = range("sentence")
        let highlight = ReaderEPUBAnchor.location(in: chapter, range: sentence, revision: "math", spineID: "chapter", sectionCount: 1)!
        precondition(ReaderEPUBAnchor.resolve(highlight, in: chapter, revision: "math") == sentence)
        let inside = range("frac").lowerBound + 1
        precondition(chapter.expandingFormulas(in: inside..<(inside + 1)) == range("frac"))
        let point = ReaderEPUBAnchor.location(in: chapter, range: inside..<inside, revision: "math", spineID: "chapter", sectionCount: 1)
        let start = range("frac").lowerBound
        precondition(point.flatMap { ReaderEPUBAnchor.resolve($0, in: chapter, revision: "math") } == start..<start)

        var fractionHeight: CGFloat?
        for (size, font) in [(CGSize(width: 320, height: 250), 100), (CGSize(width: 440, height: 300), 145)] {
            let layout = try ReaderEPUBLayout(package: package, chapter: chapter,
                configuration: .init(viewport: size, appearance: .init(textSize: font, columns: .single)))
            precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)
            let oversized = layout.pages.indices.flatMap { layout.expandableFormulas(onPage: $0) }
            precondition(oversized.filter { $0.formula.range == range("large") }.count == 1)
            for id in ids {
                let textRange = range(id)
                guard let page = layout.pageIndex(forLogicalOffset: textRange.lowerBound),
                      let rect = layout.selectionRects(for: textRange, onPage: page).first,
                      let formula = layout.formula(at: CGPoint(x: rect.midX, y: rect.midY), onPage: page) else {
                    preconditionFailure("Formula \(id) has no native bounds at \(font)%")
                }
                precondition(formula.formula.range == textRange, "Hit returned a different formula at \(id)")
                let start = layout.hit(at: CGPoint(x: rect.minX + rect.width * 0.2, y: rect.midY), onPage: page)
                let end = layout.hit(at: CGPoint(x: rect.minX + rect.width * 0.8, y: rect.midY), onPage: page)
                precondition(start?.logicalOffset == textRange.lowerBound && end?.logicalOffset == textRange.upperBound)
                if id == "diagram" || id == "static" {
                    guard case .image = formula.drawing else { preconditionFailure("Static formula image fell back to text") }
                }
                if id == "frac" {
                    if let fractionHeight { precondition(rect.height > fractionHeight * 1.25) }
                    fractionHeight = rect.height
                    let bitmap = FormulaBitmap.make(size: layout.pages[page].size)
                    layout.draw(page: page, in: bitmap)
                    precondition(FormulaBitmap.hasRule(in: rect, buffer: bitmap), "Fraction bar missing from page bitmap")
                }
            }
            let large = oversized.first { $0.formula.range == range("large") }!
            let detail = FormulaBitmap.make(size: CGSize(width: 148, height: 120))
            detail.setFillColor(CGColor(gray: 1, alpha: 1))
            detail.fill(CGRect(x: 0, y: 0, width: 148, height: 120))
            detail.translateBy(x: 148 - large.size.width, y: 120 - large.size.height)
            layout.drawFormula(large, in: detail, scale: 1)
            precondition(FormulaBitmap.hasInk(buffer: detail), "Bottom-right cells cannot be drawn at native scale")
            let last = layout.pageIndex(forLogicalOffset: range("end").lowerBound)!
            precondition(layout.visibleText(onPage: last).contains("Readable paragraph"))
        }
        print("Native MathML scripts, fractions, radicals, matrices, image alternatives, atomic CFI, bitmap and oversized detail passed")
    }

    private enum FormulaBitmap {
        static func make(size: CGSize) -> CGContext {
            let context = CGContext(data: nil, width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)),
                                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.translateBy(x: 0, y: CGFloat(context.height))
            context.scaleBy(x: 1, y: -1)
            return context
        }

        static func hasRule(in rect: CGRect, buffer: CGContext) -> Bool {
            let pixels = buffer.data!.assumingMemoryBound(to: UInt8.self)
            let minY = max(0, Int(rect.minY.rounded(.up)))
            let maxY = min(buffer.height, Int(rect.maxY))
            let minX = max(0, Int(rect.minX.rounded(.up)))
            let maxX = min(buffer.width, Int(rect.maxX))
            return (minY..<maxY).contains { y in
                let count = (minX..<maxX).count { x in pixels[y * buffer.bytesPerRow + x * 4] < 160 }
                return count >= max(3, (maxX - minX) * 3 / 4)
            }
        }

        static func hasInk(buffer: CGContext) -> Bool {
            let pixels = buffer.data!.assumingMemoryBound(to: UInt8.self)
            return (0..<buffer.height).contains { y in
                (0..<buffer.width).contains { x in pixels[y * buffer.bytesPerRow + x * 4] < 120 }
            }
        }
    }

    @MainActor
    private static func checkNativeEPUBTableResume(in root: URL) async throws {
        let file = try makeEPUB(in: root, name: "Native table resume", chapterMarkup: """
            <html><body><table style="min-width: 1400px">
                <tr><td style="min-width: 400px">Left ledger text.</td>
                    <td style="min-width: 400px">Middle ledger text.</td>
                    <td id="right" style="min-width: 600px">Right edge retains its stable original text: the last column in the ledger contains the measured totals for every shipment.</td></tr>
            </table><p>End of the ledger.</p></body></html>
            """)
        let library = ReaderLibrary(root: root.appending(path: "Table resume library"))
        let book = try await library.importBook(from: file)
        let size = CGSize(width: 330, height: 430)
        let visible = CGRect(origin: .zero, size: size)
        for flow in [ReaderWebAppearance.Flow.paginated, .scrolled] {
            var updates: [ReaderLocation] = []
            let session = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
            defer { session.stop() }
            session.setViewport(size)
            let appearance = ReaderWebAppearance(flow: flow, columns: .single)
            await session.open(file: file, book: book, edition: nil, initialPosition: nil, appearance: appearance,
                               location: { if $2 { updates.append($0) } }, restored: nil, external: { _ in })
            guard let layout = session.layout, let table = layout.pages[session.pageIndex].table,
                  let right = layout.chapter.element(withFragment: "right")?.range else {
                throw ReaderFailure.storage("The wide test table did not open in the reading viewport.")
            }
            let index = session.pageIndex
            let presentation = session.presentation
            let offset = table.fragment.width - table.frame.width
            precondition(table.needsHorizontalScroll && offset > 0)
            session.showReadingViewport(visible, tableOffset: offset, for: presentation)
            session.tablePanned(on: layout, index: index, in: visible, tableOffset: offset, for: UUID())
            session.acceptsPageArrows = false
            session.tablePanned(on: layout, index: index, in: visible, tableOffset: offset, for: presentation)
            precondition(updates.isEmpty, "Measured or inactive table movements cannot change the saved position")
            session.acceptsPageArrows = true
            session.tablePanned(on: layout, index: index, in: visible, tableOffset: offset, for: presentation)
            session.tablePanned(on: layout, index: index, in: visible, tableOffset: offset, for: presentation)
            guard updates.count == 1, let saved = updates.first, let anchor = session.readingOffset else {
                throw ReaderFailure.storage("Manual horizontal scrolling must save one table reading location.")
            }
            precondition(right.contains(anchor) && !session.canGoBack && session.presentation == presentation)
            precondition(layout.readingAnchorVisibility(at: anchor, onPage: index, in: visible, tableOffset: 0) == false)
            precondition(layout.readingAnchorVisibility(at: anchor, onPage: index, in: visible, tableOffset: offset) == true)
            precondition(layout.continuousAnchorOffset(onPage: index, in: visible, tableOffset: offset) == anchor)

            let reopened = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
            defer { reopened.stop() }
            let resized = CGSize(width: 390, height: 490)
            reopened.setViewport(resized)
            var confirmed = false
            await reopened.open(file: file, book: book, edition: nil, initialPosition: saved,
                                appearance: .init(flow: flow, textSize: 145, columns: .single),
                                location: { if $2 { updates.append($0) } }, restored: { confirmed = true }, external: { _ in })
            guard let newLayout = reopened.layout,
                  let reveal = newLayout.tableScrollOffset(for: anchor, onPage: reopened.pageIndex) else {
                throw ReaderFailure.storage("The saved table location could not be revealed after reflow.")
            }
            let newViewport = CGRect(origin: .zero, size: resized)
            reopened.showReadingViewport(newViewport, tableOffset: 0, for: reopened.presentation)
            precondition(!confirmed)
            reopened.showReadingViewport(newViewport, tableOffset: reveal, for: reopened.presentation)
            precondition(confirmed && reopened.readingOffset == anchor && updates.count == 1)
        }
        print("Native EPUB table panning saved the visible source once and restored it after reflow in both reading modes")
    }

    private static func checkNativeEPUBTables(in root: URL) throws {
        let tall = (1...54).map { String(format: "Ledger line %03d", $0) }.joined(separator: "<br/>")
        let markup = """
        <html xmlns="http://www.w3.org/1999/xhtml"><body>
          <p id="before">The table follows this paragraph.</p>
          <table id="ledger" style="min-width: 700px; width: 720px">
            <caption id="caption">December ledger</caption>
            <thead>
              <tr><th id="site" rowspan="2" scope="col">Station</th><th id="totals" colspan="2" scope="colgroup">Measured totals</th>
                <th id="remarks" rowspan="2" scope="col">Remarks</th></tr>
              <tr><th id="actual" scope="col">Actual</th><th scope="col">Expected</th></tr>
            </thead>
            <tbody>
              <tr><th id="batch" rowspan="2" scope="rowgroup">Batch A</th><td id="first">42</td><td>100</td>
                <td id="tall" style="min-width: 250px">\(tall)</td></tr>
              <tr><td>95</td><td>96</td><td id="second" headers="batch remarks">42</td></tr>
            </tbody>
            <tbody>
              <tr><th id="overflow" rowspan="0" scope="rowgroup">Batch B</th><td colspan="2">Merged value</td><td>One</td></tr>
              <tr><td colspan="2">Single row continuation</td><td>Two</td></tr>
            </tbody>
          </table>
          <p id="after">Reading continues after the ledger.</p>
        </body></html>
        """
        let file = try makeEPUB(in: root, name: "Native table fixture", chapterMarkup: markup)
        let package = try ReaderEPUBPackage(file: file)
        let chapter = try package.chapter(at: 0)
        let table = ReaderEPUBTable.read(chapter).first!
        precondition(table.columnCount == 4 && table.rowCount == 6 && table.headerCount == 2)
        func cell(_ id: String) -> ReaderEPUBTable.Cell { table.cells.first { $0.element.id == id }! }
        precondition(cell("totals").columns == 1..<3 && cell("site").rows == 0..<2)
        precondition(cell("batch").rows == 2..<4 && cell("overflow").rows == 4..<6)
        precondition(cell("second").column == 3 && table.headings(for: cell("second")).map(\.element.id) == ["remarks", "batch"])
        let second = cell("second").element.range
        let first = cell("first").element.range
        let anchor = ReaderEPUBAnchor.location(in: chapter, range: second, revision: "table", spineID: "chapter", sectionCount: 1)!
        precondition(anchor.quote == "42" && ReaderEPUBAnchor.resolve(anchor, in: chapter, revision: "table") == second)
        let encoded = try JSONEncoder().encode(anchor)
        let otherDevice = try JSONDecoder().decode(ReaderLocation.self, from: encoded)

        for (size, font) in [(CGSize(width: 310, height: 330), 100), (CGSize(width: 460, height: 350), 140)] {
            let layout = try ReaderEPUBLayout(package: package, chapter: chapter,
                configuration: .init(viewport: size, appearance: .init(textSize: font, columns: .single)))
            let previewPages = layout.progressPages()
            precondition(previewPages.count == layout.pages.count)
            for offset in 0...chapter.text.length {
                precondition(previewPages.pageIndex(at: offset) == layout.pageIndex(forLogicalOffset: offset))
            }
            let pageIndices = layout.pages.indices.filter { layout.pages[$0].table != nil }
            precondition(pageIndices.count > 3)
            precondition(layout.pages[pageIndices[0]].table!.needsHorizontalScroll)
            precondition(layout.pages[pageIndices[0]].table!.fragment.cells.contains { $0.caption && !$0.repeatHeading })
            precondition(layout.visibleText(onPage: pageIndices[0]).contains("Ledger line 001"))
            precondition(layout.pages[pageIndices[1]].table!.fragment.cells.filter(\.repeatHeading).count >= 3)
            for pageIndex in pageIndices {
                let fragment = layout.pages[pageIndex].table!.fragment
                precondition(fragment.cells.allSatisfy { cell in
                    cell.lines.allSatisfy { $0.bounds.minY >= cell.rect.minY - 0.01 && $0.bounds.maxY <= cell.rect.maxY + 0.01 }
                }, "A continuation clipped a cell line")
            }
            let visible = pageIndices.map { layout.visibleText(onPage: $0) }.joined(separator: "\n")
            precondition(visible.components(separatedBy: "Measured totals").count == 2)
            precondition(visible.contains("Single row continuation"))
            for number in 1...54 {
                let item = String(format: "Ledger line %03d", number)
                precondition(visible.components(separatedBy: item).count == 2, "Missing or duplicated \(item)")
            }
            let before = layout.pageIndex(forSelector: chapter.selector(for: chapter.element(withFragment: "before")!.range)!)!
            let after = layout.pageIndex(forSelector: chapter.selector(for: chapter.element(withFragment: "after")!.range)!)!
            precondition(before < pageIndices[0] && after > pageIndices.last!)
            let secondPage = layout.pageIndex(forLogicalOffset: second.lowerBound)!
            let firstPage = layout.pageIndex(forLogicalOffset: first.lowerBound)!
            precondition(secondPage > firstPage && layout.tableSelectionRects(for: first, onPage: secondPage).isEmpty)
            precondition(layout.pageIndex(forSelector: otherDevice.selector!) == secondPage)
            let page = layout.pages[secondPage].table!
            let selection = layout.tableSelectionRects(for: second, onPage: secondPage).first!
            let hitPoint = CGPoint(x: selection.midX, y: selection.midY)
            precondition(selection.minX > page.frame.width)
            precondition(layout.tableHit(at: hitPoint, onPage: secondPage).map { second.contains($0.logicalOffset) || $0.logicalOffset == second.upperBound } == true)
            precondition(layout.tableCell(at: hitPoint, onPage: secondPage)?.source.id == "second")
            let offset = layout.tableScrollOffset(for: second.lowerBound, onPage: secondPage)!
            precondition(offset > 0 && (offset..<offset + page.frame.width).contains(hitPoint.x))
            let viewport = CGRect(origin: .zero, size: size)
            precondition(layout.hasReadingAnchor(at: second.lowerBound, onPage: secondPage))
            precondition(!layout.hasReadingAnchor(at: second.lowerBound, onPage: firstPage))
            precondition(layout.readingAnchorVisibility(at: second.lowerBound, onPage: secondPage, in: viewport) != true)
            precondition(layout.readingAnchorVisibility(at: second.lowerBound, onPage: secondPage, in: viewport, tableOffset: 0) != true)
            precondition(layout.readingAnchorVisibility(at: second.lowerBound, onPage: secondPage, in: viewport, tableOffset: offset) == true)
            precondition(layout.readingAnchorVisibility(at: second.lowerBound, onPage: firstPage, in: viewport, tableOffset: offset) != true)
            precondition(layout.searchTargetVisibility(.body(second), onPage: secondPage, in: viewport) == false)
            precondition(layout.searchTargetVisibility(.body(second), onPage: secondPage, in: viewport, tableOffset: 0) == false)
            precondition(layout.searchTargetVisibility(.body(second), onPage: secondPage, in: viewport, tableOffset: offset) == true)
            precondition(layout.searchTargetVisibility(.body(second), onPage: firstPage, in: viewport, tableOffset: offset) == nil)
            let digit = layout.tableSelectionRects(for: second.lowerBound..<(second.lowerBound + 1), onPage: secondPage).first!
            let exposedDigit = digit.insetBy(dx: digit.width * 0.22, dy: digit.height * 0.22)
                .offsetBy(dx: page.frame.minX - offset, dy: page.frame.minY)
            precondition(layout.firstVisibleTextOffset(onPage: secondPage, in: exposedDigit, tableOffset: offset) == second.lowerBound)
            precondition(layout.firstVisibleTextOffset(onPage: secondPage, in: exposedDigit, tableOffset: nil) == nil)
            precondition(layout.hasSearchTarget(.body(second), onPage: secondPage))
            precondition(!layout.hasSearchTarget(.body(second), onPage: firstPage))
            let item = page.fragment.cells.first { $0.source.id == "second" }!
            precondition(layout.tableCellText(item) == "Remarks, Batch A, 42")
            let buffer = FormulaBitmap.make(size: CGSize(width: page.fragment.width, height: page.fragment.height))
            layout.drawTable(onPage: secondPage, in: buffer, selection: second, highlights: [])
            precondition(FormulaBitmap.hasInk(buffer: buffer))
        }
        print("Native EPUB table grid, multi-row headings, merged cells, oversized row fragments, right-column hits and CFI round-trip passed")
    }

    private static func checkNativeEPUBFixedPages(in root: URL) throws {
        let markup = """
        <html xmlns="http://www.w3.org/1999/xhtml"><head>
          <meta name="viewport" content="width=1000, height=1500"/>
          <meta name="viewport" content="width=30, height=20"/>
          <link rel="stylesheet" href="styles/layout.css"/>
        </head><body>
          <svg xmlns="http://www.w3.org/2000/svg" width="1000" height="1500" viewBox="0 0 1000 1500">
            <a href="#caption"><g transform="translate(250 900)"><path d="M-20-20 h40 v40 h-40 z" fill="#f00"/></g></a>
          </svg>
          <div class="caption"><p id="caption">Native fixed page text</p></div>
        </body></html>
        """
        let css = """
        body { margin: 0; background-image: url('../cover.png'); background-size: 100% 100%; }
        svg { position: absolute; top: 0; left: 0; }
        .caption { position: absolute; left: 10%; top: 20%; width: 320px; padding: 12px; }
        .caption p { font-size: 32px; color: #160e60; }
        """
        let url = try makeEPUB(in: root, name: "Native fixed EPUB", chapterMarkup: markup,
                               notesMarkup: "<html><body><p>Reflowable override</p></body></html>", stylesheet: css,
                               stylesheetPath: "styles/layout.css", fixedLayout: true, coverInSpine: true)
        let book = try ReaderEPUBPackage(file: url)
        let chapter = try book.chapter(at: 0)
        let image = try book.chapter(at: 1)
        let reflowable = try book.chapter(at: 2)
        precondition(chapter.fixedMarkup && chapter.viewport == "width=1000, height=1500")
        precondition(image.imagePage != nil && image.isFixedPage && !reflowable.isFixedPage)
        precondition(ReaderEPUBLayout.supportsFixedMarkup(chapter, in: book))
        let range = chapter.element(withFragment: "caption")!.range
        let size = CGSize(width: 800, height: 600)
        var previousTextFrame: CGRect?
        for zoom in [ReaderWebAppearance.FixedZoom.actualSize, .fitPage, .fitWidth] {
            var appearance = ReaderWebAppearance(theme: .dark, font: .sansSerif, textSize: 160, fixedZoom: zoom)
            let configuration = ReaderEPUBLayout.Configuration(viewport: size, appearance: appearance)
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: configuration)
            guard let page = layout.fixedPageBounds(onPage: 0), let frame = layout.selectionRects(for: range, onPage: 0).first else {
                preconditionFailure("Missing authored page or selectable text")
            }
            let scale = page.width / 1000
            precondition(layout.pages.count == 1 && abs(page.height / scale - 1500) < 0.001)
            func project(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: page.minX + x * scale, y: page.minY + y * scale)
            }
            let marker = project(250, 900)
            let focus = layout.imagePoint(at: marker, onPage: 0)
            precondition(focus.map { abs($0.x - 0.25) < 0.0001 && abs($0.y - 0.6) < 0.0001 } == true)
            precondition(layout.graphicalLink(at: marker, onPage: 0) == .book(ReaderEPUBReference(path: "chapter.xhtml", fragment: "caption")))
            precondition(layout.graphicalLink(at: project(310, 900), onPage: 0) == nil)
            if zoom == .fitPage { precondition(layout.imagePoint(at: CGPoint(x: 20, y: 20), onPage: 0) == nil) }
            let authorText = CGRect(x: (frame.minX - page.minX) / scale, y: (frame.minY - page.minY) / scale,
                                    width: frame.width / scale, height: frame.height / scale)
            precondition(abs(authorText.minX - 112) < 1 && abs(authorText.minY - 312) < 4)
            if let previousTextFrame { precondition(abs(previousTextFrame.width - authorText.width) < 0.01) }
            previousTextFrame = authorText
            guard let hit = layout.hit(at: CGPoint(x: frame.midX, y: frame.midY), onPage: 0) else {
                preconditionFailure("Text hit was lost after zoom")
            }
            precondition(range.contains(hit.logicalOffset))
            precondition(layout.searchTargetVisibility(.body(range), onPage: 0, in: frame) == true)
            let away = CGRect(x: marker.x - 4, y: marker.y - 4, width: 8, height: 8)
            precondition(layout.searchTargetVisibility(.body(range), onPage: 0, in: away) == false)
            let caption = (chapter.text.string as NSString).range(of: "text")
            let letter = layout.selectionRects(for: caption.location..<(caption.location + 1), onPage: 0).first!
            let visibleLetter = letter.insetBy(dx: letter.width * 0.22, dy: letter.height * 0.22)
            precondition(layout.firstVisibleTextOffset(onPage: 0, in: visibleLetter, tableOffset: nil) == caption.location)
            precondition(layout.firstVisibleTextOffset(onPage: 0, in: away, tableOffset: nil) == nil)
            let anchor = ReaderEPUBAnchor.location(in: chapter, range: range, revision: "fixture", spineID: "chapter", sectionCount: 3)!
            precondition(ReaderEPUBAnchor.resolve(anchor, in: chapter, revision: "fixture") == range)
            appearance.restorePublicationTypography()
            let defaults = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: .init(viewport: size, appearance: appearance))
            precondition(defaults.selectionRects(for: range, onPage: 0) == layout.selectionRects(for: range, onPage: 0))
            let bitmap = CGContext(data: nil, width: Int(layout.pages[0].size.width), height: Int(layout.pages[0].size.height),
                                   bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            bitmap.translateBy(x: 0, y: CGFloat(bitmap.height))
            bitmap.scaleBy(x: 1, y: -1)
            layout.draw(page: 0, in: bitmap)
            let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            func rgb(_ point: CGPoint) -> [UInt8] {
                let pixel = Int(point.y) * bitmap.bytesPerRow + Int(point.x) * 4
                return Array(UnsafeBufferPointer(start: pixels + pixel, count: 3))
            }
            let red = rgb(marker)
            precondition(red[0] > 225 && red[1] < 50 && red[2] < 50, "Marker was \(red) at \(marker) in \(zoom)")
            let corner = rgb(project(10, 10))
            precondition(corner[2] > 140 && corner[0] < 60 && corner[1] < 100)
            let raster = try ReaderEPUBLayout(package: book, chapter: image, configuration: configuration)
            let bounds = raster.fixedPageBounds(onPage: 0)!
            let imageFocus = ReaderPagePoint(x: 0.25, y: 0.60)
            let imagePoint = CGPoint(x: bounds.minX + bounds.width * imageFocus.x, y: bounds.minY + bounds.height * imageFocus.y)
            let resolved = raster.imagePoint(at: imagePoint, onPage: 0)!
            precondition(abs(resolved.x - 0.25) < 0.0001 && abs(resolved.y - 0.60) < 0.0001)
            let pan = layout.imagePanOffset(for: focus!, onPage: 0, viewport: size)!
            precondition(CGRect(origin: pan, size: size).contains(marker))
            if page.height > size.height { precondition(abs(pan.y + size.height / 2 - marker.y) < 0.01) }
        }
        print("Fixed EPUB authored viewport, raster and vector layers, link hits, text ranges and normalized zoom passed")
    }

    private static func checkNativeEPUBSVGText(in root: URL) throws {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" width="600" height="480" viewBox="40 20 600 480">
          <g font-family="Helvetica" font-size="28" fill="#d00">
            <text id="centered" x="280" y="104" text-anchor="middle"><title>Title metadata</title>Lake <tspan id="blue" fill="#00f" font-weight="bold">山河</tspan></text>
            <text><tspan id="first" x="90" y="172">First line</tspan><tspan id="second" x="150" y="226" dx="8" dy="4">Second line</tspan></text>
            <text x="340" y="164" text-anchor="end"><tspan id="beforeGap">One</tspan><tspan id="afterGap" dx="18">Two</tspan></text>
            <a href="#centered"><g transform="translate(270 310) rotate(24)">
              <text id="rotated" x="0" y="0" style="fill:currentColor;color:#080">Rotated words</text>
            </g></a>
            <text id="rtl" x="575" y="310" direction="rtl" text-anchor="start">كتاب</text>
          </g>
        </svg>
        """
        for standalone in [false, true] {
            let viewportWidth: CGFloat = standalone ? 800 : 600
            let inset = (viewportWidth - 600) / 2
            let fixture = standalone ? svg.replacingOccurrences(of: #"width="600""#, with: #"width="800""#) : """
                <html xmlns="http://www.w3.org/1999/xhtml"><head>
                <meta name="viewport" content="width=600,height=480"/></head><body>\(svg)</body></html>
                """
            let url = try makeEPUB(in: root, name: "Fixed SVG text \(standalone)", chapterMarkup: fixture,
                                   fixedLayout: true, svgChapter: standalone)
            let book = try ReaderEPUBPackage(file: url)
            let chapter = try book.chapter(at: 0)
            precondition(ReaderEPUBLayout.supportsFixedMarkup(chapter, in: book))
            precondition(!chapter.text.string.contains("Title metadata"))
            func source(_ id: String) -> Range<Int> { chapter.element(withFragment: id)!.range }

            for zoom in [ReaderWebAppearance.FixedZoom.actualSize, .fitPage] {
                let appearance = ReaderWebAppearance(font: .sansSerif, textSize: 160, fixedZoom: zoom)
                let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                    configuration: .init(viewport: .init(width: 520, height: 420), appearance: appearance))
                let page = layout.fixedPageBounds(onPage: 0)!
                let scale = page.width / viewportWidth
                precondition(abs(page.height / scale - 480) < 0.01)
                func selected(_ id: String) -> CGRect {
                    layout.selectionRects(for: source(id), onPage: 0).reduce(.null) { $0.union($1) }
                }
                func author(_ id: String) -> CGRect {
                    selected(id).offsetBy(dx: -page.minX - inset * scale, dy: -page.minY)
                        .applying(.init(scaleX: 1 / scale, y: 1 / scale))
                }
                let centered = author("centered")
                precondition(abs(centered.midX - 240) < 1.5 && centered.height > 22)
                precondition(abs(author("first").minX - 50) < 1)
                precondition(abs(author("second").minX - 118) < 1)
                precondition(abs(author("second").midY - author("first").midY - 58) < 1)
                precondition(abs(author("afterGap").minX - author("beforeGap").maxX - 18) < 1.5)
                precondition(abs(author("afterGap").maxX - 300) < 1.5)
                precondition(abs(author("rtl").maxX - 535) < 1.5)

                let rotated = selected("rotated")
                let point = CGPoint(x: rotated.midX, y: rotated.midY)
                guard let hit = layout.hit(at: point, onPage: 0), source("rotated").contains(hit.logicalOffset) else {
                    preconditionFailure("Unable to hit the transformed SVG text")
                }
                precondition(chapter.link(at: hit.logicalOffset, affinity: hit.affinity)
                    == .book(ReaderEPUBReference(path: chapter.reference.path, fragment: "centered")))
                precondition(layout.hit(at: CGPoint(x: rotated.minX + 1, y: rotated.maxY - 1), onPage: 0) == nil)
                let anchor = ReaderEPUBAnchor.location(in: chapter, range: source("rotated"), revision: "fixture",
                                                        spineID: book.spine[0].resource.id, sectionCount: 1)!
                precondition(ReaderEPUBAnchor.resolve(anchor, in: chapter, revision: "fixture",
                                                       requiringExactAnchor: true) == source("rotated"))

                let bitmap = FormulaBitmap.make(size: layout.pages[0].size)
                layout.draw(page: 0, in: bitmap)
                let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
                func matchingPixels(in rect: CGRect, _ predicate: (UInt8, UInt8, UInt8) -> Bool) -> Int {
                    let region = rect.integral.intersection(CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
                    guard !region.isEmpty else { return 0 }
                    var matches = 0
                    for row in Int(region.minY)..<Int(region.maxY) {
                        for column in Int(region.minX)..<Int(region.maxX) {
                            let pixel = row * bitmap.bytesPerRow + column * 4
                            if predicate(pixels[pixel], pixels[pixel + 1], pixels[pixel + 2]) { matches += 1 }
                        }
                    }
                    return matches
                }
                precondition(matchingPixels(in: selected("centered")) { $0 > 140 && $1 < 70 && $2 < 70 } > 15)
                precondition(matchingPixels(in: selected("blue")) { $0 < 70 && $1 < 70 && $2 > 180 } > 15)
                precondition(matchingPixels(in: rotated) { $0 < 100 && $1 > 90 && $2 < 100 } > 15)
                layout.draw(page: 0, in: bitmap, selection: source("rotated"))
                let highlight: (UInt8, UInt8, UInt8) -> Bool = { $0 > 235 && $1 > 200 && $2 < 205 }
                precondition(matchingPixels(in: rotated, highlight) > 15)
                let corner = CGRect(x: rotated.minX + 1, y: rotated.maxY - 4, width: 3, height: 3)
                precondition(matchingPixels(in: corner, highlight) == 0)
            }
        }
        let complex = svg.replacingOccurrences(of: #"id="rotated""#, with: #"id="rotated" rotate="0 4 8""#)
        let unsupported = try makeEPUB(in: root, name: "SVG per-glyph positioning", chapterMarkup: complex,
                                       fixedLayout: true, svgChapter: true)
        let publication = try ReaderEPUBPackage(file: unsupported)
        let perGlyph = try publication.chapter(at: 0)
        precondition(!ReaderEPUBLayout.supportsFixedMarkup(perGlyph, in: publication))
        print("Fixed EPUB SVG text preserved author size, alignment, color, rotated hits and highlights, links and source anchors")
    }

    private static func checkNativeEPUBSVGRaster(in root: URL) throws {
        let red: [UInt8] = [220, 22, 30]
        let blue: [UInt8] = [20, 42, 220]
        let green: [UInt8] = [22, 185, 47]
        let yellow: [UInt8] = [235, 201, 20]
        let white: [UInt8] = [255, 255, 255]
        var bytes = Data()
        for row in 0..<40 {
            for column in 0..<80 {
                let color = row < 20 ? (column < 40 ? red : blue) : (column < 40 ? green : yellow)
                bytes.append(contentsOf: color)
                bytes.append(255)
            }
        }
        let raster = CGImage(width: 80, height: 40, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 320,
                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                             provider: CGDataProvider(data: bytes as CFData)!, decode: nil, shouldInterpolate: false,
                             intent: .defaultIntent)!
        let source = root.appending(path: "SVG quadrant fixture.png")
        let png = CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(png, raster, nil)
        precondition(CGImageDestinationFinalize(png))

        let author = """
        <svg xmlns="http://www.w3.org/2000/svg" width="640" height="610" viewBox="10 20 640 610">
          <a href="#target"><g transform="translate(155 155) rotate(30)">
            <image href="cover.png" width="100" height="100" preserveAspectRatio="xMinYMin meet"/>
          </g></a>
          <a href="#target"><g transform="translate(430 115) rotate(-20)">
            <image href="cover.png" width="60" height="60" preserveAspectRatio="xMaxYMin slice"/>
          </g></a>
          <a href="#target"><g transform="translate(440 250)">
            <image href="cover.png" width="60" height="60" preserveAspectRatio="xMaxYMin slice" style="overflow:visible"/>
          </g></a>
          <a href="#target"><g transform="translate(440 375) scale(-1 1.3)">
            <image href="cover.png" width="50" height="100" preserveAspectRatio="none"/>
          </g></a>
          <a href="#target"><image href="cover.png" style="x:80px;y:400px;width:80px"/></a>
          <a href="#target"><image href="cover.png" width="80" height="40" transform="translate(200 400) scale(0 1)"/></a>
          <text id="target" x="50" y="590">Target</text>
        </svg>
        """
        let file = try makeEPUB(in: root, name: "Native SVG image placements", chapterMarkup: author, fixedLayout: true,
                                svgChapter: true, coverImage: source)
        let book = try ReaderEPUBPackage(file: file)
        let chapter = try book.chapter(at: 0)
        precondition(ReaderEPUBLayout.supportsFixedMarkup(chapter, in: book))
        let meet = CGAffineTransform(translationX: 155, y: 155).rotated(by: .pi / 6)
        let slice = CGAffineTransform(translationX: 430, y: 115).rotated(by: -.pi / 9)
        let mirrored = CGAffineTransform(translationX: 440, y: 375).scaledBy(x: -1, y: 1.3)
        let target = ReaderEPUBChapter.Link.book(ReaderEPUBReference(path: "chapter.svg", fragment: "target"))
        let viewport = CGSize(width: 480, height: 395)

        for zoom in [ReaderWebAppearance.FixedZoom.actualSize, .fitPage] {
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: viewport, appearance: .init(fixedZoom: zoom)))
            let page = layout.fixedPageBounds(onPage: 0)!
            let scale = page.width / 640
            let bitmap = FormulaBitmap.make(size: layout.pages[0].size)
            layout.draw(page: 0, in: bitmap)
            let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            func check(_ label: String, _ x: CGFloat, _ y: CGFloat, _ matrix: CGAffineTransform = .identity,
                       color: [UInt8], linked: Bool) {
                let position = CGPoint(x: x, y: y).applying(matrix)
                let point = CGPoint(x: page.minX + (position.x - 10) * scale, y: page.minY + (position.y - 20) * scale)
                let pixel = Int(point.y) * bitmap.bytesPerRow + Int(point.x) * 4
                let rgb = (0..<3).map { pixels[pixel + $0] }
                precondition(zip(rgb, color).allSatisfy { abs(Int($0.0) - Int($0.1)) < 8 },
                             "\(label) had pixels \(rgb), expected \(color)")
                precondition(layout.graphicalLink(at: point, onPage: 0) == (linked ? target : nil), label)
                if linked {
                    let anchor = layout.imagePoint(at: point, onPage: 0)!
                    precondition(abs(anchor.x - (position.x - 10) / 640) < 0.0001
                                 && abs(anchor.y - (position.y - 20) / 610) < 0.0001, label)
                }
            }
            check("Rotated upper-left", 25, 12, meet, color: red, linked: true)
            check("Rotated lower-right", 75, 38, meet, color: yellow, linked: true)
            check("Meet letterbox", 25, 75, meet, color: white, linked: false)
            check("Outside rotated image", -10, 23, meet, color: white, linked: false)
            check("Slice upper-right", 15, 15, slice, color: blue, linked: true)
            check("Slice lower-right", 45, 45, slice, color: yellow, linked: true)
            check("Slice clipped before transform", -20, 15, slice, color: white, linked: false)
            check("Explicit overflow", 410, 265, color: red, linked: true)
            check("Mirrored and stretched upper-left", 12, 15, mirrored, color: red, linked: true)
            check("Mirrored and stretched lower-right", 40, 80, mirrored, color: yellow, linked: true)
            check("Intrinsic height", 100, 410, color: red, linked: true)
            check("Beyond intrinsic height", 100, 450, color: white, linked: false)
            check("Singular transform", 200, 410, color: white, linked: false)
        }
        print("Fixed EPUB SVG images preserved pixel orientation, aspect alignment, clipping, and exact link hits at both zooms")
    }

    private static func checkNativeEPUBFixedImageAlternatives(in root: URL) throws {
        let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><meta name="viewport" content="width=600,height=800"/></head><body>
              <p style="position:absolute;left:40px;top:25px;width:240px">Before the illustrations.</p>
              <a href="#caption"><img src="missing.png" alt="Diagram in the original box."
                style="position:absolute;left:40px;top:100px;width:240px;height:72px"/></a>
              <svg xmlns="http://www.w3.org/2000/svg" width="600" height="800" viewBox="0 0 600 800"
                style="position:absolute;left:0;top:0">
                <a href="#caption"><g transform="translate(380 100) rotate(18)">
                  <image href="absent.png" width="155" height="75"><title>Rotated chart</title></image>
                </g></a>
              </svg>
              <div style="position:absolute;left:40px;top:240px;width:105px;height:42px;overflow:hidden">
                <a href="#caption"><img src="missing-detail.png" alt="Clipped image text in a fixed rectangle."
                  style="width:280px;height:50px"/></a>
              </div>
              <img src="missing-miniature.png" alt="Mini" style="position:absolute;left:40px;top:325px;width:45px;height:12px"/>
              <img src="cover.png" alt="Existing image description" style="position:absolute;left:380px;top:240px;width:50px;height:80px"/>
              <img src="hidden.png" alt="Hidden image description" style="display:none;width:20px;height:20px"/>
              <p id="caption" style="position:absolute;left:40px;top:400px;width:400px">Caption keeps its original source.</p>
            </body></html>
            """
        let url = try makeEPUB(in: root, name: "Fixed illustration alternatives", chapterMarkup: markup, fixedLayout: true)
        let book = try ReaderEPUBPackage(file: url)
        let chapter = try book.chapter(at: 0)
        precondition(ReaderEPUBLayout.supportsFixedMarkup(chapter, in: book))
        let caption = chapter.element(withFragment: "caption")!.range
        let selector = chapter.selector(for: caption)!
        let target = ReaderEPUBChapter.Link.book(.init(path: "chapter.xhtml", fragment: "caption"))
        let viewport = CGSize(width: 660, height: 520)
        let svg = CGAffineTransform(rotationAngle: 18 * .pi / 180)
            .concatenating(CGAffineTransform(translationX: 380, y: 100))

        for zoom in [ReaderWebAppearance.FixedZoom.fitPage, .fitWidth, .actualSize] {
            let appearance = ReaderWebAppearance(theme: .dark, textSize: 155, fixedZoom: zoom)
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: viewport, appearance: appearance))
            let page = layout.fixedPageBounds(onPage: 0)!
            let scale = page.width / 600
            let projection = CGAffineTransform(scaleX: scale, y: scale)
                .concatenating(CGAffineTransform(translationX: page.minX, y: page.minY))
            func project(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(projection) }
            let focus = layout.imagePoint(at: project(160, 135), onPage: 0)!
            precondition(abs(focus.x - 160.0 / 600) < 0.0001 && abs(focus.y - 135.0 / 800) < 0.0001)
            precondition(layout.graphicalLink(at: project(160, 135), onPage: 0) == target)
            precondition(layout.hit(at: project(110, 112), onPage: 0) == nil)
            let rotated = CGPoint(x: 72, y: 32).applying(svg).applying(projection)
            precondition(layout.graphicalLink(at: rotated, onPage: 0) == target)
            let outsideRotated = CGPoint(x: -5, y: 30).applying(svg).applying(projection)
            precondition(layout.graphicalLink(at: outsideRotated, onPage: 0) == nil)
            precondition(layout.graphicalLink(at: project(90, 259), onPage: 0) == target)
            precondition(layout.graphicalLink(at: project(165, 259), onPage: 0) == nil)
            precondition(layout.pageIndex(forSelector: selector) == 0 && chapter.logicalRange(for: selector) == caption)
            precondition(layout.selectionRects(for: caption, onPage: 0).first.map { abs($0.minY - project(0, 400).y) < 3 } == true)
            let spoken = layout.accessibilityText(onPage: 0)
            precondition(spoken.contains("Before the illustrations.\nDiagram in the original box."))
            precondition(spoken.components(separatedBy: "Rotated chart").count == 2 && spoken.contains("Mini"))
            precondition(spoken.contains("Clipped image text in a fixed rectangle.") && spoken.contains("Caption keeps its original source."))
            precondition(!spoken.contains("Existing image description") && !spoken.contains("Hidden image description"))
            precondition(!layout.visibleText(onPage: 0).contains("Diagram in the original box."))

            let size = layout.pages[0].size
            let bitmap = CGContext(data: nil, width: Int(size.width.rounded(.up)), height: Int(size.height.rounded(.up)), bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            bitmap.translateBy(x: 0, y: CGFloat(bitmap.height))
            bitmap.scaleBy(x: 1, y: -1)
            layout.draw(page: 0, in: bitmap)
            let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            func hasInk(_ region: CGRect) -> Bool {
                let rect = region.applying(projection).integral
                return (Int(rect.minY)..<Int(rect.maxY)).contains { row in
                    (Int(rect.minX)..<Int(rect.maxX)).contains { col in pixels[row * bitmap.bytesPerRow + col * 4] < 120 }
                }
            }
            precondition(hasInk(CGRect(x: 40, y: 100, width: 240, height: 72)))
            precondition(hasInk(CGRect(x: 0, y: 0, width: 130, height: 28).applying(svg)))
            precondition(hasInk(CGRect(x: 40, y: 325, width: 45, height: 12)))
            precondition(!hasInk(CGRect(x: 150, y: 242, width: 145, height: 35)))
        }
        print("Fixed EPUB XHTML and SVG missing illustration alternatives, viewport clipping, links, source anchors and zoom passed")
    }

    @MainActor
    private static func checkNativeEPUBFixedSpreads(in root: URL) async throws {
        let source = root.appending(path: "Fixed EPUB spread source")
        let target = root.appending(path: "Fixed EPUB spread.epub")
        try FileManager.default.createDirectory(at: source.appending(path: "META-INF"), withIntermediateDirectories: true)
        func write(_ value: String, _ path: String) throws { try Data(value.utf8).write(to: source.appending(path: path)) }
        try write("application/epub+zip", "mimetype")
        try write("""
        <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0"><rootfiles>
        <rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
        """, "META-INF/container.xml")
        try write("""
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="id">fixture.fixed.spread</dc:identifier><dc:title>Spread</dc:title><dc:language>en</dc:language>
                <meta property="rendition:layout">pre-paginated</meta><meta property="rendition:spread">auto</meta>
            </metadata>
            <manifest>
                <item id="cover" href="cover.png" media-type="image/png" properties="cover-image"/>
                <item id="left" href="left.xhtml" media-type="application/xhtml+xml" properties="svg"/>
                <item id="right" href="right.xhtml" media-type="application/xhtml+xml" properties="svg"/>
            </manifest>
            <spine page-progression-direction="ltr">
                <itemref idref="cover" properties="rendition:page-spread-center"/>
                <itemref idref="left" properties="rendition:page-spread-left"/>
                <itemref idref="right" properties="page-spread-right"/>
                <itemref idref="right" properties="rendition:spread-none"/>
            </spine>
        </package>
        """, "book.opf")
        try makePublicationCover(source.appending(path: "cover.png"))
        for (name, height, other) in [("left", 1600, "right"), ("right", 1500, "left")] {
            try write("""
            <html xmlns="http://www.w3.org/1999/xhtml"><head><meta name="viewport" content="width=1000, height=\(height)"/>
            <style>body { margin: 0; background-image: url(cover.png); background-size: 100% 100%; }
            p { position: absolute; left: 100px; top: 200px; font-size: 40px; } svg { position: absolute; }</style></head>
            <body><svg xmlns="http://www.w3.org/2000/svg" width="1000" height="\(height)" viewBox="0 0 1000 \(height)">
                <a href="\(other).xhtml#caption"><circle cx="250" cy="\(height * 3 / 5)" r="24" fill="red"/></a>
                <a href="\(other).xhtml#panel"><circle cx="130" cy="360" r="25" fill="blue"/></a>
                <g id="panel" transform="translate(700 1030)"><rect width="120" height="120" fill="green"/></g>
                <circle id="hidden" cx="80" cy="80" r="30" style="display:none"/>
            </svg><p id="caption">\(name) page text</p>
            <img id="figure" src="cover.png" style="position:absolute;left:800px;top:1370px;width:220px;height:120px"/>
            </body></html>
            """, "\(name).xhtml")
        }
        try zipEPUB(target, source: source, entries: ["META-INF/container.xml", "book.opf", "cover.png", "left.xhtml", "right.xhtml"])
        let book = try ReaderEPUBPackage(file: target)
        let landscape = CGSize(width: 960, height: 680)
        let portrait = CGSize(width: 680, height: 960)
        let plans = book.fixedSpreads(viewport: landscape, columns: .automatic)
        guard let plan = plans[1] else { preconditionFailure("Expected the authored pair") }
        precondition(plan == plans[2] && plan.left == 1 && plan.right == 2 && plan.joinsArtwork)
        precondition(plans[0] == nil && plans[3] == nil, "Cover and spread-none must be single pages")
        precondition(book.fixedSpreads(viewport: portrait, columns: .automatic).isEmpty)
        precondition(book.fixedSpreads(viewport: landscape, columns: .single).isEmpty)
        precondition(book.fixedSpreads(viewport: portrait, columns: .double)[2] == plan)
        let rtl = ReaderEPUBSpread.plan([.init(section: 1, side: .right), .init(section: 2, side: .left),
                                        .init(section: 3, fixed: false), .init(section: 4, side: .left)], rightToLeft: true)
        precondition(rtl[1]?.left == 2 && rtl[1]?.right == 1 && rtl[1]?.sections == [1, 2])
        precondition(rtl[3] == nil && rtl[4]?.left == 4 && rtl[4]?.right == nil)
        let chapters = try [book.chapter(at: 1), book.chapter(at: 2)]
        let focus = ReaderPagePoint(x: 0.25, y: 0.60)
        for (zoom, magnification) in [(ReaderWebAppearance.FixedZoom.fitPage, 1.0), (.actualSize, 1.0), (.fitWidth, 1.8)] {
            let settings = ReaderEPUBLayout.Configuration(viewport: landscape, appearance: .init(fixedZoom: zoom),
                                                          fixedMagnification: magnification)
            let spread = try ReaderEPUBFixedSpread(plan: plan, chapters: chapters, package: book, configuration: settings)!
            let canvas = spread.geometry
            let left = canvas.rect(for: 1)!
            let right = canvas.rect(for: 2)!
            precondition(abs(left.height / right.height - 1600.0 / 1500.0) < 0.0001)
            precondition(left.maxX == right.minX && canvas.page(at: CGPoint(x: right.minX, y: right.midY)) == nil)
            precondition(canvas.page(at: CGPoint(x: right.midX, y: (left.maxY + right.maxY) / 2)) == nil)
            for (section, destination) in [(1, "right.xhtml"), (2, "left.xhtml")] {
                let layout = spread.layouts[section]!
                let rect = canvas.rect(for: section)!
                let marker = CGPoint(x: rect.minX + rect.width * focus.x, y: rect.minY + rect.height * focus.y)
                let page = canvas.page(at: marker)!
                precondition(page.section == section)
                precondition(abs(page.point.x - focus.x) * rect.width < 0.5 && abs(page.point.y - focus.y) * rect.height < 0.5)
                let local = CGPoint(x: marker.x - rect.minX, y: marker.y - rect.minY)
                precondition(layout.graphicalLink(at: local, onPage: 0) == .book(.init(path: destination, fragment: "caption")))
                let excerpt = layout.chapter.element(withFragment: "caption")!.range
                let text = layout.selectionRects(for: excerpt, onPage: 0)[0]
                let hit = layout.hit(at: CGPoint(x: text.midX, y: text.midY), onPage: 0)!
                precondition(excerpt.contains(hit.logicalOffset))
                let panel = layout.chapter.element(withFragment: "panel")!
                let graphic = layout.fixedGraphicPoint(for: panel)
                let height = section == 1 ? 1600.0 : 1500.0
                precondition(abs((graphic?.x ?? 0) - 0.76) < 0.0001 && abs((graphic?.y ?? 0) - 1090 / height) < 0.0001)
                let center = CGPoint(x: landscape.width / 2, y: landscape.height / 2)
                let pan = canvas.panOffset(for: section, point: page.point, at: center)!
                precondition(CGRect(origin: pan, size: landscape).contains(marker))
            }
            if zoom == .fitPage { precondition(canvas.page(at: CGPoint(x: 4, y: 4)) == nil) }
            if canvas.canvas.width >= landscape.width * 1.5 {
                for (preferred, expected, margin) in [(1, 2, 0.25), (2, 1, 0.75)] {
                    let offset = right.minX - landscape.width * margin
                    let visible = CGRect(origin: CGPoint(x: offset, y: 0), size: landscape)
                    precondition(visible.intersects(left) && visible.intersects(right))
                    let focus = canvas.focus(in: visible, preferredSection: preferred)!
                    precondition(focus.section == expected)
                    let active = canvas.rect(for: expected)!
                    let x = active.minX + active.width * focus.point.x
                    let y = active.minY + active.height * focus.point.y
                    precondition(hypot(x - visible.midX, y - visible.midY) <= 0.5)
                }
            }
        }
        let synthetic = ReaderEPUBSpread.plan([.init(section: 1), .init(section: 2)], rightToLeft: false)[1]!
        let gutter = ReaderEPUBSpreadGeometry(spread: synthetic, dimensions: [1: .init(width: 1000, height: 1600),
                                                     2: .init(width: 1000, height: 1500)], viewport: landscape, zoom: .fitPage)!
        precondition(gutter.page(at: CGPoint(x: gutter.rect(for: 1)!.maxX + 6, y: gutter.rect(for: 2)!.midY)) == nil)
        precondition(gutter.focus(in: .zero, preferredSection: 2) == nil)
        precondition(gutter.focus(in: CGRect(origin: .zero, size: landscape), preferredSection: 2)?.section == 2)
        let location = ReaderLocation(resource: "right.xhtml", spineID: book.spine[2].fixedLocationID,
                                      selectorVersion: 1, publicationRevision: "fixture", pagePoint: focus)
        let decoded = try JSONDecoder().decode(ReaderLocation.self, from: JSONEncoder().encode(location))
        precondition(book.fixedSection(for: decoded, revision: "fixture") == 2 && book.fixedSection(for: decoded, revision: "different") == nil)
        precondition(book.spine[2].fixedLocationID != book.spine[3].fixedLocationID)
        let single = try ReaderEPUBLayout(package: book, chapter: chapters[1],
            configuration: .init(viewport: portrait, appearance: .init(columns: .single, fixedZoom: .actualSize)))
        let canvas = single.fixedPageBounds(onPage: 0)!
        let marker = CGPoint(x: canvas.minX + canvas.width * focus.x, y: canvas.minY + canvas.height * focus.y)
        let pan = single.imagePanOffset(for: decoded.pagePoint!, onPage: 0, viewport: portrait)!
        precondition(CGRect(origin: pan, size: portrait).contains(marker))
        precondition(single.graphicalLink(at: marker, onPage: 0) == .book(.init(path: "left.xhtml", fragment: "caption")))
        precondition(single.showsFixedPoint(focus, onPage: 0, in: CGRect(origin: pan, size: portrait)))
        let bottom = ReaderPagePoint(x: 0.25, y: 0.95)
        precondition(!single.showsFixedPoint(bottom, onPage: 0, in: CGRect(origin: .zero, size: portrait)))
        let bottomPan = single.imagePanOffset(for: bottom, onPage: 0, viewport: portrait)!
        precondition(single.showsFixedPoint(bottom, onPage: 0, in: CGRect(origin: bottomPan, size: portrait)))
        let frame = single.continuousFrame(onPage: 0, mode: .horizontal)
        precondition(single.continuousLeadingOffset(forFixedPoint: bottom, onPage: 0, mode: .horizontal)
            == canvas.minY + canvas.height * bottom.y - frame.minY)
        precondition(!single.showsFixedPoint(bottom, onPage: 0, in: .zero))
        print("Fixed EPUB spreads preserved cover, authored sides, gutter, links, text and the right page across zoom and single-page restore")
        try await checkNativeFixedGraphicLinks(target, in: root, viewport: landscape)

        let manifest = try String(contentsOf: source.appending(path: "book.opf"), encoding: .utf8)
        let finalSpread = manifest.replacingOccurrences(of: #"<itemref idref="right" properties="rendition:spread-none"/>"#, with: "")
        for direction in ["ltr", "rtl"] {
            let opf = if direction == "rtl" {
                finalSpread.replacingOccurrences(of: #"page-progression-direction="ltr""#, with: #"page-progression-direction="rtl""#)
                    .replacingOccurrences(of: "rendition:page-spread-left", with: "rendition:page-spread-right")
                    .replacingOccurrences(of: #"properties="page-spread-right""#, with: #"properties="page-spread-left""#)
            } else {
                finalSpread
            }
            try write(opf, "book.opf")
            let file = root.appending(path: "Final fixed EPUB spread \(direction).epub")
            try zipEPUB(file, source: source, entries: ["META-INF/container.xml", "book.opf", "cover.png", "left.xhtml", "right.xhtml"])
            try await checkNativeEPUBFixedSpreadCompletion(file, in: root, viewport: landscape, rightToLeft: direction == "rtl")
        }
        print("Fixed EPUB completion uses the visible final page in both reading directions")
    }

    @MainActor
    private static func checkNativeFixedGraphicLinks(_ file: URL, in root: URL, viewport: CGSize) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Fixed graphical links library"))
        let book = try await library.importBook(from: file)
        let package = try ReaderEPUBPackage(file: file)
        let session = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
        defer { session.stop() }
        session.setViewport(viewport)
        let source = ReaderPagePoint(x: 0.13, y: 360.0 / 1600)
        let start = ReaderLocation(resource: "left.xhtml", spineID: package.spine[1].fixedLocationID,
                                   selectorVersion: 1, publicationRevision: book.id, pagePoint: source)
        var writes: [ReaderLocation] = []
        await session.open(file: file, book: book, edition: nil, initialPosition: start,
                           appearance: .init(columns: .double, fixedZoom: .actualSize),
                           location: { if $2 { writes.append($0) } }, restored: nil, external: { _ in })
        guard let left = session.layout, left.chapter.spineIndex == 1,
              let link = left.graphicalLink(at: CGPoint(x: 130, y: 360), onPage: 0) else {
            throw ReaderFailure.storage("The graphical link fixture did not open on the left page.")
        }
        precondition(link == .book(.init(path: "right.xhtml", fragment: "panel")))
        func confirmMove(from origin: UUID, section: Int, expected point: ReaderPagePoint) async throws {
            let previousWrites = writes.count
            for _ in 0..<150 where session.presentation == origin { try await Task.sleep(for: .milliseconds(10)) }
            guard let measured = session.fixedPagePoint, abs(measured.x - point.x) < 0.0001,
                  abs(measured.y - point.y) < 0.0001, let slot = session.fixedSpread?.geometry.rect(for: section),
                  let pan = session.fixedPanOffset(), let page = session.layout, page.chapter.spineIndex == section else {
                throw ReaderFailure.storage("The graphic fragment did not move to the drawn target.")
            }
            let visible = CGRect(origin: pan, size: viewport).offsetBy(dx: -slot.minX, dy: -slot.minY)
            precondition(writes.count == previousWrites && page.showsFixedPoint(point, onPage: 0, in: visible))
            session.showReadingViewport(visible, for: session.presentation)
            for _ in 0..<100 where writes.count == previousWrites { try await Task.sleep(for: .milliseconds(10)) }
            precondition(writes.count == previousWrites + 1 && writes.last?.resource == page.chapter.reference.path
                && writes.last?.spineID == package.spine[section].fixedLocationID)
        }

        var origin = session.presentation
        session.tapLink(link, on: left, point: source)
        try await confirmMove(from: origin, section: 2, expected: ReaderPagePoint(x: 0.76, y: 1090.0 / 1500))
        precondition(session.canGoBack)
        origin = session.presentation
        session.navigate("back", "")
        try await confirmMove(from: origin, section: 1, expected: source)
        precondition(session.canGoForward)

        guard let returned = session.layout else { throw ReaderFailure.storage("The source spread did not return.") }
        origin = session.presentation
        session.tapLink(.book(.init(path: "right.xhtml", fragment: "figure")), on: returned, point: nil)
        // The rightmost 20 source units are outside the fixed sheet.
        try await confirmMove(from: origin, section: 2, expected: ReaderPagePoint(x: 0.9, y: 1430.0 / 1500))

        guard let right = session.layout else { throw ReaderFailure.storage("The illustration page did not open.") }
        origin = session.presentation
        session.tapLink(.book(.init(path: "right.xhtml", fragment: "hidden")), on: right, point: nil)
        for _ in 0..<100 where session.positionError == nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(session.positionError != nil && session.presentation == origin && writes.count == 3)
        print("Fixed EPUB graphic links used transformed SVG and clipped XHTML image positions, with confirmed history and hidden-target rejection")
    }

    @MainActor
    private static func checkNativeEPUBFixedSpreadCompletion(_ file: URL, in root: URL, viewport: CGSize,
                                                          rightToLeft: Bool) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Fixed spread completion library"))
        let book = try await library.importBook(from: file)
        let session = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
        defer { session.stop() }
        let size = CGRect(origin: .zero, size: viewport)
        var updates: [(location: ReaderLocation, finished: Bool)] = []
        session.setViewport(viewport)
        await session.open(file: file, book: book, edition: nil, initialPosition: nil,
                           appearance: .init(columns: .double, fixedZoom: .actualSize),
                           location: { if $2 { updates.append(($0, $1)) } }, restored: nil, external: { _ in })
        session.navigate("next", "")
        for _ in 0..<200 {
            if !updates.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let geometry = session.fixedSpread?.geometry, let first = geometry.rect(for: 1),
              let last = geometry.rect(for: 2), let opened = updates.last else {
            throw ReaderFailure.storage("The final fixed spread did not open.")
        }
        precondition((last.minX < first.minX) == rightToLeft)
        let openingViewport = CGRect(origin: session.fixedPanOffset()!, size: viewport)
        precondition(!openingViewport.contains(CGPoint(x: last.midX, y: last.midY)))
        guard !opened.finished, opened.location.reachedPublicationEnd == false else {
            throw ReaderFailure.storage("A final spread opened on the penultimate page was marked finished.")
        }

        let finalViewport = size.offsetBy(dx: last.minX, dy: 50)
        session.showFixedPanViewport(finalViewport, for: UUID())
        precondition(session.visiblePanBookmarkLocation() == nil)
        let readingWrites = updates.count
        session.showFixedPanViewport(finalViewport, for: session.presentation)
        guard let bookmark = session.visiblePanBookmarkLocation(), bookmark.resource == "right.xhtml",
              bookmark.spineID?.hasPrefix("epub-spine:") == true, let point = bookmark.pagePoint else {
            throw ReaderFailure.storage("The bookmark did not use the visible page during a spread pan.")
        }
        precondition(abs(point.x * last.width + last.minX - finalViewport.midX) <= 0.5)
        precondition(abs(point.y * last.height + last.minY - finalViewport.midY) <= 0.5)
        precondition(updates.count == readingWrites)

        func checkFocus(on section: Int, point: ReaderPagePoint, viewport: CGSize, operation: String) throws {
            guard let layout = session.layout, layout.chapter.spineIndex == section,
                  let focus = session.fixedPagePoint, abs(focus.x - point.x) < 0.0001, abs(focus.y - point.y) < 0.0001,
                  let pan = session.fixedPanOffset() else {
                throw ReaderFailure.storage("Fixed EPUB lost the live pan focus after \(operation).")
            }
            let origin = session.fixedSpread?.geometry.rect(for: section)?.origin ?? .zero
            let visible = CGRect(origin: pan, size: viewport).offsetBy(dx: -origin.x, dy: -origin.y)
            precondition(layout.showsFixedPoint(point, onPage: 0, in: visible) && updates.count == readingWrites)
        }

        let spreadPresentation = session.presentation
        let portrait = CGSize(width: viewport.height, height: viewport.width)
        session.setViewport(portrait)
        try checkFocus(on: 2, point: point, viewport: portrait, operation: "a portrait resize")
        session.setViewport(viewport)
        session.showFixedPanViewport(finalViewport, for: spreadPresentation)
        precondition(session.visiblePanBookmarkLocation() == nil, "A pan measured against the old spread must be ignored")

        let firstViewport = size.offsetBy(dx: first.minX, dy: 50)
        precondition(firstViewport.intersection(last).isEmpty)
        session.showFixedPanViewport(firstViewport, for: session.presentation)
        guard let firstPoint = session.visiblePanBookmarkLocation()?.pagePoint else {
            throw ReaderFailure.storage("The other spread page did not report a live pan.")
        }
        session.applyAppearance(.init(columns: .single, fixedZoom: .actualSize))
        try checkFocus(on: 1, point: firstPoint, viewport: viewport, operation: "switching to single page")
        precondition(session.fixedSpread == nil)
        session.applyAppearance(.init(columns: .double, fixedZoom: .actualSize))
        try checkFocus(on: 1, point: firstPoint, viewport: viewport, operation: "switching back to two pages")

        session.imagePanned(in: firstViewport)
        precondition(updates.last?.location.resource == "left.xhtml" && updates.last?.finished == false)

        let glimpseX = rightToLeft ? first.minX - 32 : first.maxX - size.width + 32
        let glimpse = size.offsetBy(dx: glimpseX, dy: 50)
        precondition(glimpse.intersection(last).width == 32)
        session.imagePanned(in: glimpse)
        guard let previous = updates.last, previous.location.resource == "left.xhtml",
              (previous.location.progression ?? 1) < 1, !previous.finished,
              previous.location.reachedPublicationEnd == false else {
            throw ReaderFailure.storage("A glimpse of the facing page prematurely completed the book.")
        }
        try await library.savePosition(previous.location, for: book.id, reachedEnd: previous.finished)
        let reading = try await library.snapshot().books.first { $0.id == book.id }
        precondition(reading?.status == .reading && reading?.location == previous.location)
        let reopened = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
        defer { reopened.stop() }
        reopened.setViewport(portrait)
        await reopened.open(file: file, book: book, edition: nil, initialPosition: reading?.location,
                            appearance: .init(columns: .single, fixedZoom: .actualSize),
                            location: { if $2 { updates.append(($0, $1)) } }, restored: nil, external: { _ in })
        guard let reopenedPage = reopened.layout, let savedPoint = previous.location.pagePoint,
              let pan = reopened.fixedPanOffset() else {
            throw ReaderFailure.storage("The saved fixed page did not reopen in portrait.")
        }
        precondition(reopenedPage.chapter.spineIndex == 1 && reopened.fixedSpread == nil)
        precondition(reopenedPage.showsFixedPoint(savedPoint, onPage: 0, in: CGRect(origin: pan, size: portrait)))

        session.imagePanned(in: finalViewport)
        guard let final = updates.last, final.location.resource == "right.xhtml", final.finished,
              final.location.reachedPublicationEnd == true, final.location.progression == 1 else {
            throw ReaderFailure.storage("Panning onto the final fixed page did not complete the book.")
        }
        try await library.savePosition(final.location, for: book.id, reachedEnd: final.finished)
        let finished = try await library.snapshot().books.first { $0.id == book.id }
        precondition(finished?.status == .finished && finished?.location == final.location)

        for zoom in [ReaderWebAppearance.FixedZoom.fitPage, .fitWidth] {
            let fit = ReaderEPUBSession(library: library, readingLease: nil, readOnly: true)
            defer { fit.stop() }
            updates = []
            fit.setViewport(viewport)
            await fit.open(file: file, book: book, edition: nil, initialPosition: nil,
                           appearance: .init(columns: .double, fixedZoom: zoom),
                           location: { if $2 { updates.append(($0, $1)) } }, restored: nil, external: { _ in })
            fit.navigate("next", "")
            for _ in 0..<200 {
                if !updates.isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(updates.last?.location.resource == "left.xhtml" && updates.last?.finished == true)
        }
    }

    private static func checkNativeEPUBCombinedText(in root: URL) throws {
        for mode in ["vertical-rl", "vertical-lr", "horizontal-tb"] {
            let css = """
                body { writing-mode: \(mode); font-size: 30px; }
                .combine { text-combine-upright: all; }
                .digits { text-combine-upright: digits; }
                .off { text-combine-upright: none; }
                """
            let prose = String(repeating: "重排之后仍然保留原文和原来的锚点。", count: 20)
            let url = try makeEPUB(in: root, name: "EPUB combined text \(mode)", chapterMarkup: """
                <html><head><style>\(css)</style></head><body>
                  <p>甲<a class="combine" id="pair" href="#target">12</a>乙</p>
                  <p class="digits">第23回，2026年第8日，<span class="off">77</span>、１２。</p>
                  <p style="text-combine-upright:digits 4">1842 年与 12345。</p>
                  <p style="text-combine-upright:digits 4">12<b>34</b></p>
                  <p>甲<span style="-epub-text-combine:horizontal">AB</span>乙</p>
                  <p>甲<span class="combine">x<em>yz</em></span>乙</p>
                  <p id="target">\(prose)</p>
                  <p>丙<span class="combine" id="late">56</span>丁</p>
                </body></html>
                """)
            let book = try ReaderEPUBPackage(file: url)
            let chapter = try book.chapter(at: 0)
            let appearance = ReaderWebAppearance(columns: .single)
            let typography = try ReaderEPUBTypography(chapter: chapter, stylesheet: .init(sources: [css], chapter: chapter), appearance: appearance)
            let source = chapter.text.string as NSString
            let collected = typography.combinedText.map { source.substring(with: NSRange($0.source)) }
            let vertical = mode != "horizontal-tb"
            precondition(collected == (vertical ? ["12", "23", "8", "1842", "AB", "56"] : []), "\(mode): \(collected)")
            let viewport = CGSize(width: 360, height: 360)
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: .init(viewport: viewport, appearance: appearance))
            precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)
            guard vertical else { continue }
            let pair = chapter.element(withFragment: "pair")!.range
            let selector = chapter.selector(for: pair)!
            let page = layout.pageIndex(forSelector: selector)!
            let cell = layout.selectionRects(for: pair, onPage: page)[0]
            precondition(abs(cell.height - 30) < 0.1 && abs(cell.width - 30) < 0.1, "Combined digits should occupy one 30-point cell")
            let middle = pair.lowerBound + 1
            let left = layout.selectionRects(for: pair.lowerBound..<middle, onPage: page)[0]
            let right = layout.selectionRects(for: middle..<pair.upperBound, onPage: page)[0]
            precondition(left.width > 0 && right.width > 0 && abs(left.maxX - right.minX) < 0.1)
            precondition(abs(left.midY - right.midY) < 0.1 && left.width + right.width <= cell.width + 0.1)
            let caret = layout.selectionCaret(at: middle, edge: .start, onPage: page)!
            precondition(caret.bar.height > caret.bar.width && abs(caret.bar.midX - left.maxX) < 0.1)
            let hit = layout.hit(at: CGPoint(x: caret.bar.midX, y: cell.midY), onPage: page)!
            let target = ReaderEPUBChapter.Link.book(.init(path: "chapter.xhtml", fragment: "target"))
            precondition(hit.logicalOffset == middle && chapter.link(at: hit.logicalOffset, affinity: hit.affinity) == target)
            let edge = layout.hit(at: CGPoint(x: cell.maxX - 0.25, y: cell.midY), onPage: page)!
            precondition(edge.logicalOffset == pair.upperBound && chapter.link(at: edge.logicalOffset, affinity: edge.affinity) == target)

            let scale = 2
            let bitmap = CGContext(data: nil, width: Int(viewport.width) * scale, height: Int(viewport.height) * scale,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            bitmap.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            bitmap.translateBy(x: 0, y: -viewport.height)
            layout.draw(page: page, in: bitmap)
            func ink(in rect: CGRect) -> (rows: Set<Int>, columns: Set<Int>) {
                let pixels = bitmap.data!.assumingMemoryBound(to: UInt8.self)
                let area = rect.applying(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))).integral
                var result: (rows: Set<Int>, columns: Set<Int>) = ([], [])
                for y in Int(area.minY)..<Int(area.maxY) {
                    for x in Int(area.minX)..<Int(area.maxX) where pixels[y * bitmap.bytesPerRow + x * 4] < 110 {
                        result.rows.insert(y)
                        result.columns.insert(x)
                    }
                }
                return result
            }
            precondition(ink(in: left.insetBy(dx: 1, dy: 3)).rows.intersection(ink(in: right.insetBy(dx: 1, dy: 3)).rows).count > 3,
                         "Both glyphs must draw side by side on the same horizontal rows")
            let previous = layout.selectionRects(for: (pair.lowerBound - 1)..<pair.lowerBound, onPage: page)[0]
            let digits = ink(in: cell.insetBy(dx: 0, dy: 3)).columns
            let ideograph = ink(in: previous.insetBy(dx: 0, dy: 1)).columns
            let digitCenter = (digits.min()! + digits.max()!) / 2
            let ideographCenter = (ideograph.min()! + ideograph.max()!) / 2
            precondition(abs(digitCenter - ideographCenter) < 6 * scale, "The combined glyphs should align with the column center")

            var larger = appearance
            larger.textSize = 150
            let resized = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: CGSize(width: 275, height: 230), appearance: larger))
            let late = chapter.element(withFragment: "late")!.range
            let lateSelector = chapter.selector(for: late)!
            let relocated = resized.pageIndex(forSelector: lateSelector)!
            precondition(relocated > page && chapter.logicalRange(for: lateSelector) == late)
            let resizedCell = resized.selectionRects(for: late, onPage: relocated)[0]
            precondition(abs(resizedCell.height - 45) < 0.1 && abs(resizedCell.width - 45) < 0.1)
            precondition(resized.pages.indices.map { resized.visibleText(onPage: $0) }.joined() == chapter.text.string)
        }
        print("Native EPUB horizontal-in-vertical composition preserved CSS groups, individual digits, bitmap geometry, links and resized anchors")
    }

    private static func checkNativeEPUBVerticalLineBreaks(in root: URL) throws {
        let prose = String(repeating: "甲（乙、丙）丁《戊己》庚辛：壬癸；「子丑」，寅卯！辰巳？甲EPC，丙Swift：『垂直』丁2026年乙。戊“字符”己。", count: 8)
        let closing: Set<Character> = Set("、，。；：！？）》」』】〉〕〗”’")
        let opening: Set<Character> = Set("（《「『【〈〔〖“‘")
        var results: [[String]] = []
        for mode in ["vertical-rl", "vertical-lr"] {
            let url = try makeEPUB(in: root, name: "EPUB vertical punctuation \(mode)", chapterMarkup: """
                <html lang="zh"><head><style>body { writing-mode:\(mode);font-size:20px; }</style></head>
                <body><p>\(prose)</p><p id="forced">原书换行“<br/>，照原书排版。</p></body></html>
                """, notesMarkup: """
                <html lang="zh"><head><style>body { writing-mode:\(mode);font-size:20px; }
                .combine { text-combine-upright: all; }</style></head><body>
                <p>甲乙丙<span class="combine" id="before-comma">12</span>，丁戊。</p>
                <p>丁戊“<span class="combine" id="after-quote">34</span>”庚辛。</p>
                </body></html>
                """, notesLinear: true)
            let book = try ReaderEPUBPackage(file: url)
            let chapter = try book.chapter(at: 0)
            let text = chapter.text.string as NSString
            var runs: [String] = []
            for height: CGFloat in [75, 84, 135, 168] {
                let appearance = ReaderWebAppearance(columns: .single)
                let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                    configuration: .init(viewport: CGSize(width: 225, height: height), appearance: appearance))
                let lines = layout.pages.flatMap(\.columns).flatMap(\.lines)
                let content = lines.map { text.substring(with: NSRange($0.layoutRange)) }
                precondition(content.joined() == chapter.text.string && layout.pages.count > 2)
                for (current, next) in zip(content, content.dropFirst()) where current.last?.isNewline != true {
                    let before = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    let after = next.trimmingCharacters(in: .whitespacesAndNewlines)
                    precondition(before.last.map { !opening.contains($0) } ?? true, "\(mode) at \(height): opening punctuation at the end of \(before)")
                    precondition(after.first.map { !closing.contains($0) } ?? true, "\(mode) at \(height): closing punctuation at the start of \(after)")
                }
                precondition(content.contains { $0.hasSuffix("“\n") } && content.contains { $0.hasPrefix("，照") })
                let forced = chapter.element(withFragment: "forced")!.range
                let selector = chapter.selector(for: forced)!
                let page = layout.pageIndex(forSelector: selector)!
                precondition(layout.logicalRange(onPage: page)?.contains(forced.lowerBound) == true)
                precondition(!layout.selectionRects(for: forced, onPage: page).isEmpty)
                runs += content
            }
            results.append(runs)

            let mixed = try book.chapter(at: 1)
            let combined = try ReaderEPUBLayout(package: book, chapter: mixed,
                configuration: .init(viewport: CGSize(width: 225, height: 75), appearance: .init(columns: .single)))
            for (fragment, previous) in [("before-comma", false), ("after-quote", true)] {
                let number = mixed.element(withFragment: fragment)!.range
                let punctuation = previous ? number.lowerBound - 1 : number.upperBound
                let page = combined.pageIndex(forLogicalOffset: number.lowerBound)!
                precondition(combined.pageIndex(forLogicalOffset: punctuation) == page)
                let cell = combined.selectionRects(for: number, onPage: page).first!
                let mark = combined.selectionRects(for: punctuation..<(punctuation + 1), onPage: page).first!
                precondition(mark.minX...mark.maxX ~= cell.midX, "Combined digits and their punctuation should share a column")
            }
            precondition(combined.pages.indices.map { combined.visibleText(onPage: $0) }.joined() == mixed.text.string)
        }
        precondition(results[0] == results[1])
        print("Native EPUB vertical line breaks preserved punctuation, explicit breaks, reading order and selection anchors")
    }

    private static func checkNativeEPUBMixedWritingModes(in root: URL) throws {
        let longNote = (1...32).map { "<p>Entry \($0). This horizontal annotation keeps reading order when it crosses a page boundary.</p>" }.joined()
        for mode in ["vertical-rl", "vertical-lr"] {
            let url = try makeEPUB(in: root, name: "EPUB mixed writing modes \(mode)", chapterMarkup: """
                <html xmlns:epub="http://www.idpf.org/2007/ops" lang="zh"><head><style>
                body { writing-mode: \(mode); font-size: 22px; }
                aside { writing-mode: horizontal-tb; font-size: 16px; }
                #note { width: 156px; }
                #long { width: 100%; }
                </style></head><body>
                <p id="source">竖排正文<a epub:type="noteref" id="callout" href="#note">注一</a>。</p>
                <aside epub:type="footnote" id="note"><p>Wide horizontal note.</p>
                  <p><a id="return" href="#source">Back to source</a></p><p>插图<img src="cover.png"/></p>
                </aside>
                <p id="after">竖排正文继续。</p>
                <aside id="long">\(longNote)</aside>
                <p id="tail">回到竖排结尾。</p>
                </body></html>
                """, pageDirection: mode == "vertical-rl" ? "rtl" : "ltr")
            let book = try ReaderEPUBPackage(file: url)
            let chapter = try book.chapter(at: 0)
            let appearance = ReaderWebAppearance(columns: .single)
            let viewport = CGSize(width: 490, height: 390)
            let layout = try ReaderEPUBLayout(package: book, chapter: chapter, configuration: .init(viewport: viewport, appearance: appearance))
            let source = chapter.element(withFragment: "source")!.range
            let note = chapter.element(withFragment: "note")!.range
            let after = chapter.element(withFragment: "after")!.range
            let back = chapter.element(withFragment: "return")!.range
            let saved = chapter.selector(for: back)!
            let page = layout.pageIndex(forSelector: saved)!
            precondition(page == layout.pageIndex(forLogicalOffset: source.lowerBound) && page == layout.pageIndex(forLogicalOffset: after.lowerBound))
            let fields = layout.pages[page].columns
            let noteField = fields.first { $0.lines.first?.mode == .horizontal }!
            precondition(abs(noteField.bounds.width - 156) < 0.1 && noteField.lines.count >= 3)
            let sourceX = layout.selectionRects(for: source, onPage: page)[0].midX
            let afterX = layout.selectionRects(for: after, onPage: page)[0].midX
            if mode == "vertical-rl" {
                precondition(sourceX > noteField.bounds.maxX && afterX < noteField.bounds.minX)
            } else {
                precondition(sourceX < noteField.bounds.minX && afterX > noteField.bounds.maxX)
            }
            let noteCaret = layout.selectionCaret(at: note.lowerBound, edge: .start, onPage: page)!
            let bodyCaret = layout.selectionCaret(at: source.lowerBound, edge: .start, onPage: page)!
            precondition(noteCaret.bar.height > noteCaret.bar.width && bodyCaret.bar.width > bodyCaret.bar.height)
            let selection = layout.selectionRects(for: back, onPage: page)[0]
            let textViewport = selection.insetBy(dx: -1, dy: -1)
            precondition(layout.readingAnchorVisibility(at: back.lowerBound, onPage: page, in: textViewport) == true)
            precondition(layout.readingAnchorVisibility(at: back.lowerBound, onPage: page, in: textViewport.offsetBy(dx: 0, dy: viewport.height)) != true)
            let hit = layout.hit(at: CGPoint(x: selection.midX, y: selection.midY), onPage: page)!
            precondition(back.contains(hit.logicalOffset))
            let sourceWord = (chapter.text.string as NSString).range(of: "source", options: [], range: NSRange(back))
            let firstVisible = sourceWord.location
            let firstGlyph = layout.selectionRects(for: firstVisible..<(firstVisible + 1), onPage: page)[0]
            let clippedNote = firstGlyph.insetBy(dx: firstGlyph.width / 4, dy: firstGlyph.height / 4)
            precondition(layout.continuousAnchorOffset(onPage: page, in: clippedNote) == firstVisible,
                         "A clipped horizontal footnote must save the visible text, not the offscreen line start")
            precondition(chapter.link(at: hit.logicalOffset, affinity: hit.affinity) == .book(.init(path: "chapter.xhtml", fragment: "source")))
            let callout = chapter.element(withFragment: "callout")!
            guard case .book(let destination) = callout.link else { preconditionFailure("Missing footnote link") }
            precondition(chapter.offset(for: destination) == note.lowerBound)

            let long = chapter.element(withFragment: "long")!.range
            let firstLong = layout.pageIndex(forLogicalOffset: long.lowerBound)!
            let lastLong = layout.pageIndex(forLogicalOffset: long.upperBound - 1)!
            precondition(firstLong < lastLong && firstLong > page)
            precondition(layout.pages[(firstLong + 1)..<lastLong].flatMap(\.columns).flatMap(\.lines).allSatisfy { $0.mode == .horizontal })
            let tail = chapter.element(withFragment: "tail")!.range
            let end = layout.pageIndex(forLogicalOffset: tail.lowerBound)!
            precondition(layout.selectionCaret(at: tail.lowerBound, edge: .start, onPage: end)!.bar.width > 2)
            precondition(layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined() == chapter.text.string)

            var reading = appearance
            reading.textSize = 150
            reading.flow = .scrolled
            let narrow = try ReaderEPUBLayout(package: book, chapter: chapter,
                configuration: .init(viewport: CGSize(width: 280, height: 300), appearance: reading))
            let restored = narrow.pageIndex(forSelector: saved)!
            precondition(chapter.logicalRange(for: saved) == back && !narrow.selectionRects(for: back, onPage: restored).isEmpty)
            precondition(narrow.selectionCaret(at: back.lowerBound, edge: .start, onPage: restored)!.bar.height > 2)
            let position = ReaderEPUBAnchor.location(in: chapter, range: firstVisible..<firstVisible,
                                                      revision: "mixed-writing", spineID: book.spine[0].resource.id,
                                                      sectionCount: book.spine.count)!
            let recovered = ReaderEPUBAnchor.resolve(position, in: chapter, revision: "mixed-writing")
            precondition(recovered == firstVisible..<firstVisible)
            let visiblePage = narrow.pageIndex(forLogicalOffset: firstVisible)!
            let visibleMode = narrow.writingMode
            let frame = narrow.continuousFrame(onPage: visiblePage, mode: visibleMode)
            let leading = narrow.continuousLeadingOffset(forLogicalOffset: firstVisible, onPage: visiblePage, mode: visibleMode) ?? 0
            var exposure = frame
            if visibleMode == .verticalLeftToRight { exposure.origin.x += leading }
            exposure.size.width -= leading
            precondition(narrow.readingAnchorVisibility(at: firstVisible, onPage: visiblePage, in: exposure) == true,
                         "The clipped note anchor must be visible after changing text size and viewport")
            precondition(narrow.pages.indices.map { narrow.visibleText(onPage: $0) }.joined() == chapter.text.string)
        }
        print("Native EPUB mixed writing modes preserved horizontal footnotes, vertical continuation, note links and resized anchors")
    }

    private static func checkVerticalDescenderDrawing(in root: URL) throws {
        try checkVerticalDescenderDrawing(in: root, writingMode: "vertical-rl", progression: .rightToLeft)
        try checkVerticalDescenderDrawing(in: root, writingMode: "vertical-lr", progression: .leftToRight)
    }

    private static func checkVerticalDescenderDrawing(in root: URL, writingMode: String, progression: CTFrameProgression) throws {
        let styles = "body { writing-mode: \(writingMode); font-size: 32px; }"
        let markup = """
        <html><head><style>\(styles)</style></head><body>
        <p style="letter-spacing:0.12em">gl ql yl pl jl</p><p>甲 gl 乙 g\u{0308}l</p></body></html>
        """
        let url = try makeEPUB(in: root, name: "Vertical Descenders \(writingMode)", chapterMarkup: markup)
        let book = try ReaderEPUBPackage(file: url)
        let chapter = try book.chapter(at: 0)
        let size = CGSize(width: 320, height: 320)
        let appearance = ReaderWebAppearance(columns: .single)
        let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                                         configuration: .init(viewport: size, appearance: appearance))
        let original = try ReaderEPUBTypography(chapter: chapter, stylesheet: .init(sources: [styles], chapter: chapter), appearance: appearance)
        let bounds = layout.pages[0].columns[0].bounds
        let rect = CGRect(x: bounds.minX, y: size.height - bounds.maxY, width: bounds.width, height: bounds.height)
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(original.attributed), CFRange(),
                                             CGPath(rect: rect, transform: nil),
                                             [kCTFrameProgressionAttributeName: progression.rawValue] as CFDictionary)
        let scale = 4
        func bitmap() -> CGContext {
            let context = CGContext(data: nil, width: Int(size.width) * scale, height: Int(size.height) * scale,
                                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.setFillColor(ReaderEPUBTypography.background(appearance.theme))
            context.fill(CGRect(origin: .zero, size: size))
            return context
        }
        let before = bitmap()
        CTFrameDraw(frame, before)
        let after = bitmap()
        after.translateBy(x: 0, y: size.height)
        after.scaleBy(x: 1, y: -1)
        layout.draw(page: 0, in: after)

        func ink(in bitmap: CGContext, rect: CGRect) -> [CGPoint] {
            let scaled = rect.applying(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))).integral
            let bytes = bitmap.data!.assumingMemoryBound(to: UInt8.self)
            var points: [CGPoint] = []
            for y in Int(scaled.minY)..<Int(scaled.maxY) {
                for x in Int(scaled.minX)..<Int(scaled.maxX) where bytes[y * bitmap.bytesPerRow + x * 4] < 120 {
                    points.append(CGPoint(x: x, y: y))
                }
            }
            return points
        }
        let text = chapter.text.string as NSString
        let pairs = ["gl", "ql", "yl", "pl", "jl", "g\u{0308}l"].map { text.range(of: $0) }
            + [text.range(of: "gl", options: .backwards)]
        for pair in pairs {
            let descender = pair.location
            let l = NSMaxRange(pair) - 1
            let descenderRect = layout.selectionRects(for: descender..<l, onPage: 0)[0].insetBy(dx: -2, dy: 0)
            let lRect = layout.selectionRects(for: l..<(l + 1), onPage: 0)[0].insetBy(dx: -2, dy: 0)
            let lift = original.attributed.attribute(ReaderEPUBTypography.verticalDescenderLift, at: descender, effectiveRange: nil) as! CGFloat
            let area = descenderRect.union(descenderRect.offsetBy(dx: 0, dy: -lift))
            let oldInk = ink(in: before, rect: area)
            let newInk = ink(in: after, rect: area)
            let oldL = ink(in: before, rect: lRect)
            precondition(!oldInk.isEmpty && !newInk.isEmpty && !oldL.isEmpty)
            let top = (oldInk.map(\.y).min()! - newInk.map(\.y).min()!) / CGFloat(scale)
            let bottom = (oldInk.map(\.y).max()! - newInk.map(\.y).max()!) / CGFloat(scale)
            precondition(abs(top - lift) <= 0.5 && abs(bottom - lift) <= 0.5,
                         "\(writingMode) \(text.substring(with: pair)) moved \(top), \(bottom) pt at its top and bottom, expected \(lift) pt")
            precondition(oldInk.map(\.x).min() == newInk.map(\.x).min())
            precondition(oldL == ink(in: after, rect: lRect), "Vertical l should stay in place")
        }
    }

    @MainActor
    private static func checkNativeEPUBChapter(in root: URL) async throws {
        let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="ja"><head>
            <meta name="viewport" content="width=800,height=600"/>
            <style>p::before { content: 'a  b'; }</style>
            <link rel="stylesheet" href="local%20style.css"/><link rel="stylesheet" href="https://example.org/style.css"/>
            </head><body>
            <p id="first" dir="rtl">  甲🙂乙<!-- a comment --><![CDATA[丙]]>&amp; <a id="cross" href="notes.xhtml#脚注" onclick="ignored()">   下一段 </a> <em>   终 </em><br/>再行<ruby>漢<rt>かん</rt><rp>(</rp></ruby></p>
            <p id="second"><img src="cover.png" alt="Cover"/><img src="https://example.org/cover.png"/><script>script text</script><span hidden="hidden">hidden text</span>末行</p>
            <pre> a  b
            c</pre>
            </body></html>
            """
        let file = try makeEPUB(in: root, name: "Native Chapter", chapterMarkup: markup,
                                notesMarkup: "<html><body><p id=\"脚注\">注释</p></body></html>")
        let package = try ReaderEPUBPackage(file: file)
        let chapter = try package.chapter(at: 0)
        let text = chapter.text
        precondition(text.string == "甲🙂乙丙& 下一段 终\n再行漢\n末行\n a  b\nc", "Native chapter text: \(text.string)")
        precondition(text.paragraphs.count == 3 && chapter.viewport == "width=800,height=600")
        precondition(chapter.element(withFragment: "first")?.language == "ja" && chapter.element(withFragment: "first")?.direction == "rtl")
        guard let link = chapter.element(withFragment: "cross"), case .book(let note) = link.link else {
            preconditionFailure("Missing native cross-chapter footnote")
        }
        precondition(note.path == "notes.xhtml" && note.fragment == "脚注" && link.attributes["onclick"] == nil)
        let footnote = try package.chapter(at: 1)
        precondition(footnote.element(withFragment: "脚注")?.range == 0..<2)
        precondition(chapter.elements.compactMap(\.image).map(\.path) == ["cover.png"])
        guard chapter.stylesheets.count == 2, case .embedded(let css, _) = chapter.stylesheets[0],
              case .resource(let stylesheet, _) = chapter.stylesheets[1] else { preconditionFailure("Missing local stylesheets") }
        precondition(css.contains("a  b") && stylesheet.path == "local style.css")
        let source = ReaderEPUBPoint(path: [4, 2, 1], offset: 5)
        precondition(text.sourcePoint(at: 3, affinity: .after) == source)
        precondition(text.logicalOffset(of: source, affinity: .after) == 3)
        let collapsed = text.sourcePoint(at: 7, affinity: .before)
        precondition(collapsed == ReaderEPUBPoint(path: [4, 2, 2, 1], offset: 3))
        precondition(collapsed.flatMap { text.logicalOffset(of: $0, affinity: .before) } == 7)
        let ruby = chapter.elements.first { $0.name == "rt" }
        precondition(ruby?.auxiliaryText?.string == "かん")
        if let ruby {
            let reading = ruby.auxiliaryText?.sourcePoint(at: 1, affinity: .after)
            precondition(reading == ReaderEPUBPoint(path: ruby.path + [1], offset: 1))
        }
        let range = 3..<10
        guard let selector = chapter.selector(for: range) else { preconditionFailure("Missing native range CFI") }
        precondition(chapter.logicalRange(for: selector) == range && footnote.logicalRange(for: selector) == nil)
        let pointSelector = chapter.selector(for: 3..<3)
        precondition(pointSelector.flatMap { chapter.logicalRange(for: $0) } == 3..<3)
        precondition(chapter.selector(for: 2..<3) == nil)
        precondition(chapter.logicalRange(for: "epubcfi(/6/2!/4/2[wrong]/1:5)") == nil)
        precondition(chapter.logicalRange(for: "epubcfi(/6/2!/4/2[first]/1:5)") == 3..<3)
        let escaped = ReaderEPUBCFI(package: [.init(index: 6), .init(index: 2, id: "a[乙],;^=()")],
                                    start: .init(steps: [.init(index: 4), .init(index: 1)], offset: 5, affinity: .before))
        precondition(ReaderEPUBCFI(escaped.selector) == escaped)

        let browser = try await openPublicationFixture(file, handler: OpenCapture())
        let legacy = try await browser.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            const doc = view.renderer.getContents()[0].doc;
            const range = doc.createRange();
            range.setStart(doc.getElementById('first').firstChild, 5);
            range.setEnd(doc.getElementById('cross').firstChild, 6);
            const decoded = view.resolveCFI(selector).anchor(doc).toString().replace(/\\s+/g, ' ');
            return [view.getCFI(0, range), decoded];
            """, arguments: ["selector": selector], in: nil, contentWorld: .page)
        guard let values = legacy as? [String], values.count == 2 else { preconditionFailure("Missing legacy EPUB CFI") }
        precondition(chapter.logicalRange(for: values[0]) == range && values[1] == "乙丙& 下一段", "CFI bridge: \(values)")

        let malformed = try makeEPUB(in: root, name: "Older XHTML",
                                     chapterMarkup: "<!doctype html><p hidden id=\"gone\">hidden<p>旧&nbsp;文<br>末行")
        let olderPackage = try ReaderEPUBPackage(file: malformed)
        let older = try olderPackage.chapter(at: 0)
        precondition(older.text.string == "旧\u{00a0}文\n末行" && older.element(withFragment: "gone") == nil)
        precondition(older.logicalRange(for: "epubcfi(/6/2!/4/4/1:0)") == 0..<0)
        let imported = try await ReaderLibrary(root: root.appending(path: "Native Chapter Import")).importBook(from: malformed)
        precondition(imported.format == .epub)
        print("Native EPUB logical paragraphs, UTF-16 maps, CFI interoperability, static resources, ruby and legacy HTML passed")
    }

    private static func checkNativeEPUBPackage(in root: URL, valid: URL, protected: URL, oversized: URL,
                                               truncated: URL) throws {
        let epub = try ReaderEPUBPackage(file: valid)
        precondition(epub.version == "3.0" && epub.title == "书内标题" && epub.language == "zh")
        precondition(epub.authors == ["Archive Author"] && epub.cover?.path == "cover.png")
        guard let item = epub.spine.first, let target = epub.contentResource(for: item)?.reference,
              let text = try epub.data(for: target) else { preconditionFailure("Missing native EPUB chapter") }
        precondition(String(decoding: text, as: UTF8.self).contains("Sample text"))
        let nav = try epub.navigation()
        precondition(nav.contents.map(\.title) == ["Chapter"] && nav.contents.first?.target == target)

        for (file, failure) in [(protected, ReaderEPUBError.protectedBook), (oversized, .resourceLimit), (truncated, .invalidArchive)] {
            do {
                _ = try ReaderEPUBPackage(file: file)
                preconditionFailure("Native EPUB validation accepted \(file.lastPathComponent)")
            } catch let error as ReaderEPUBError {
                precondition(error == failure)
            }
        }

        var damaged = try Data(contentsOf: valid)
        guard let payload = damaged.range(of: Data("application/epub+zip".utf8)) else {
            preconditionFailure("Missing stored mimetype entry")
        }
        damaged[payload.lowerBound] = 0
        let wrongCRC = root.appending(path: "Wrong CRC.epub")
        try damaged.write(to: wrongCRC)
        let archive = try ReaderEPUBArchive(file: wrongCRC)
        do {
            _ = try archive.data(for: "mimetype")
            preconditionFailure("Native ZIP reader accepted a wrong CRC")
        } catch ReaderEPUBError.invalidArchive {}

        let source = root.appending(path: "EPUB 2 Contents")
        let files = [
            "mimetype": "application/epub+zip",
            "META-INF/container.xml": """
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="OPS/Book%20Index.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """,
            "OPS/Book Index.opf": """
            <package xmlns="http://www.idpf.org/2007/opf" version="2.0">
              <metadata><meta name="cover" content="front"/></metadata>
              <manifest>
                <item id="toc" href="Navigation/toc.ncx" media-type="application/x-dtbncx+xml"/>
                <item id="foreign" href="foreign.xml" media-type="application/xml" fallback="chapter"/>
                <item id="chapter" href="Text/章节%201.xhtml" media-type="application/xhtml+xml"/>
                <item id="front" href="Images/front.jpg" media-type="image/jpeg"/>
              </manifest>
              <spine toc="toc" page-progression-direction="rtl"><itemref idref="foreign" id="first"/><itemref idref="chapter" id="second"/></spine>
            </package>
            """,
            "OPS/Navigation/toc.ncx": """
            <!DOCTYPE ncx PUBLIC "-//NISO//DTD ncx 2005-1//EN" "http://www.daisy.org/z3986/2005/ncx-2005-1.dtd">
            <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/">
              <navMap><navPoint><navLabel><text>Section</text></navLabel>
                <navPoint><navLabel><text>第一章</text></navLabel><content src="../Text/章节%201.xhtml#%E6%AE%B5"/></navPoint>
              </navPoint></navMap>
              <pageList><pageTarget><navLabel><text>i</text></navLabel><content src="../Text/章节%201.xhtml"/></pageTarget></pageList>
            </ncx>
            """,
            "OPS/Text/章节 1.xhtml": "<html><body><p id=\"段\">第一章</p></body></html>"
        ]
        for (name, contents) in files {
            let path = source.appending(path: name)
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: path)
        }
        let legacy = root.appending(path: "Native EPUB 2.epub")
        try zipEPUB(legacy, source: source, entries: files.keys.filter { $0 != "mimetype" }.sorted())
        let package = try ReaderEPUBPackage(file: legacy)
        precondition(package.version == "2.0" && package.cover?.path == "OPS/Images/front.jpg" && package.readingDirection == "rtl")
        guard let first = package.spine.first, let fallback = package.contentResource(for: first) else {
            preconditionFailure("Missing EPUB 2 fallback chapter")
        }
        precondition(first.elementID == "first" && fallback.id == "chapter" && fallback.reference?.path == "OPS/Text/章节 1.xhtml")
        let outline = try package.navigation()
        precondition(outline.contents.first?.children.first?.target?.fragment == "段")
        precondition(outline.pages.first?.target == fallback.reference)
        let firstChapter = try package.chapter(at: 0)
        let repeatedChapter = try package.chapter(at: 1)
        let firstSelector = firstChapter.selector(for: 0..<1)
        precondition(firstChapter.reference == repeatedChapter.reference && firstSelector != repeatedChapter.selector(for: 0..<1))
        precondition(firstSelector.flatMap { repeatedChapter.logicalRange(for: $0) } == nil)
        precondition(ReaderEPUBReference(href: "../../outside.xhtml", from: "OPS/book.opf") == nil)
        precondition(ReaderEPUBReference(href: "%2e%2e/%2foutside.xhtml", from: "OPS/book.opf") == nil)
        print("Native EPUB 2 and 3 archive, spine, NCX, navigation, path and resource checks passed")
    }

    @MainActor
    private static func checkMOBIPublications(in root: URL) async throws {
        let folder = root.appending(path: "Mobipocket")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = ReaderLibrary(root: folder.appending(path: "Library"))
        let legacy = folder.appending(path: "Legacy.MOBI")
        func write(_ value: Int, at start: Int, width: Int, in bytes: inout Data) {
            for offset in 0..<width {
                bytes[start + offset] = UInt8(truncatingIfNeeded: value >> (8 * (width - offset - 1)))
            }
        }
        let opening = "<html><body><p>Café.</p><p><a filepos=\"0000000000\">Next topic</a></p><mbp:pagebreak/>"
        let target = "<p>The destination follows the accented text.</p></body></html>"
        let encodedOpening = opening.data(using: .windowsCP1252)!
        let address = String(format: "%010d", encodedOpening.count)
        let content = (opening.replacingOccurrences(of: "0000000000", with: address) + target)
            .data(using: .windowsCP1252)!
        let firstOffset = 96
        let title = Data("Legacy Edition".utf8)
        let headerLength = 232
        let titleOffset = 16 + headerLength
        var fixture = Data(repeating: 0, count: firstOffset + titleOffset)
        fixture.replaceSubrange(60..<68, with: "BOOKMOBI".utf8)
        write(2, at: 76, width: 2, in: &fixture)
        write(firstOffset, at: 78, width: 4, in: &fixture)
        write(fixture.count + title.count, at: 86, width: 4, in: &fixture)
        write(1, at: firstOffset, width: 2, in: &fixture)
        write(content.count, at: firstOffset + 4, width: 4, in: &fixture)
        write(1, at: firstOffset + 8, width: 2, in: &fixture)
        write(4096, at: firstOffset + 10, width: 2, in: &fixture)
        fixture.replaceSubrange(firstOffset + 16..<firstOffset + 20, with: "MOBI".utf8)
        for (offset, value) in [
            (20, headerLength), (24, 2), (28, 1252), (32, 1), (36, 6), (84, titleOffset),
            (88, title.count), (108, Int(UInt32.max)), (244, Int(UInt32.max)),
        ] {
            write(value, at: firstOffset + offset, width: 4, in: &fixture)
        }
        fixture.append(title)
        fixture.append(content)
        try fixture.write(to: legacy)
        let decoded = try ReaderKindleFile(file: legacy)
        try decoded.readTextRecords { range, data in
            precondition(range == 0..<content.count && data == content)
            precondition(decoded.encoding.decode(data).contains("Café."))
        }
        let book = try await library.importBook(from: legacy)
        precondition(book.format == .mobi && book.title == "Legacy Edition")
        let original = try await library.file(for: book)
        let browser = try await openPublicationFixture(original, revision: book.id)
        let link = try await browser.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            if (view.book.toc?.length) return 'unexpected outline';
            const first = view.renderer.getContents()[0]?.doc;
            if (!first?.body.textContent.includes('Café.')) return 'wrong code page';
            const reference = first.querySelector('a[filepos]');
            if (!reference) return 'no filepos hyperlink';
            return await window.reader.navigate('location', reference.getAttribute('href'));
            """, arguments: [:], in: nil, contentWorld: .page)
        let destination = try await browser.evaluateJavaScript("""
            document.querySelector('foliate-view').renderer.getContents()[0]?.doc.body.textContent
            """)
        precondition(destination as? String == "The destination follows the accented text.",
                     "MOBI6 filepos link did not resolve by byte offset: \(String(describing: link))")
        let targetPosition = try await browser.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            const index = view.renderer.getContents()[0].index;
            return await window.reader.goToAnchor({selector: view.lastLocation.cfi, resource: String(view.book.sections[index].id),
                spineID: view.book.sections[index].spineID, publicationRevision: revision}, false);
            """, arguments: ["revision": book.id], in: nil, contentWorld: .page)
        guard let positionFields = targetPosition as? [String: Any] else {
            preconditionFailure("MOBI did not return an anchor at the link destination")
        }
        let data = try JSONSerialization.data(withJSONObject: positionFields)
        let location = try JSONDecoder().decode(ReaderLocation.self, from: data)
        precondition(location.spineID?.hasPrefix("mobi6:1:") == true && location.publicationRevision == book.id)

        _ = try await library.savePosition(location, for: book.id, reachedEnd: false)
        let bookmark = ReaderBookmark(bookID: book.id, location: location, title: "Legacy link target")
        try await library.addBookmark(bookmark)
        let peer = ReaderLibrary(root: folder.appending(path: "Peer"))
        let changes = try await library.pendingCloudChanges()
        try await peer.stageCloudChanges(changes.map { .init(change: $0, systemFields: Data([1])) })
        _ = try await peer.advanceCloudCheckpoint("mobi", to: Data([1]))
        let catalog = try await peer.snapshot()
        precondition(catalog.localBooks.isEmpty && catalog.bookmarks == [bookmark] && catalog.books.first?.location == location)
        let installed = try await peer.installCloudFile(legacy, for: book)
        let copy = try Data(contentsOf: installed)
        precondition(copy == fixture)
        let reopened = try await openPublicationFixture(installed, revision: book.id, position: positionFields, textSize: 150)
        let resumed = try await reopened.evaluateJavaScript("""
            document.querySelector('foliate-view').renderer.getContents()[0]?.doc.body.textContent
            """)
        precondition(resumed as? String == destination as? String)
        let native = try ReaderMOBI6Publication(file: ReaderKindleFile(file: installed))
        let first = try native.chapter(at: 0)
        let second = try native.chapter(at: 1)
        precondition(first.text.string.contains("Café.") && native.spine[1].resource.id == location.spineID)
        guard case let .book(target)? = first.elements.first(where: { $0.link != nil })?.link,
              let range = ReaderEPUBAnchor.resolve(location, in: second, revision: book.id),
              let offset = second.offset(for: target) else {
            preconditionFailure("A saved legacy MOBI6 bookmark or its filepos link did not migrate")
        }
        precondition(target.path == "1" && range.lowerBound == offset)
        var large = ReaderWebAppearance(columns: .single)
        large.textSize = 150
        let layout = try ReaderEPUBLayout(package: native, chapter: second,
            configuration: .init(viewport: .init(width: 410, height: 460), appearance: large))
        precondition(layout.visibleText(onPage: layout.pageIndex(forLogicalOffset: offset)!) == destination as? String)
        let legacyRange = try await reopened.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            const page = view.renderer.getContents().find(item => item.index === 1);
            const range = page.doc.createRange();
            const text = page.doc.querySelector('p').firstChild;
            range.setStart(text, 0);
            range.setEnd(text, text.length);
            const section = view.book.sections[page.index];
            return { selector: view.getCFI(page.index, range), resource: String(section.id),
                     spineID: section.spineID, quote: range.toString() };
            """, in: nil, contentWorld: .page)
        guard let fields = legacyRange as? [String: String], let quote = fields["quote"] else {
            throw ReaderFailure.storage("The old MOBI6 renderer did not provide the citation range.")
        }
        let legacyLocation = ReaderLocation(selector: fields["selector"], resource: fields["resource"],
                                            spineID: fields["spineID"], selectorVersion: 1,
                                            publicationRevision: book.id, quote: quote)
        let legacyCitation = ReaderAICitationTarget(label: "Legacy MOBI6", anchor: .web(legacyLocation), text: quote)
        guard let cited = legacyCitation.reflowRange(in: second, revision: book.id, spineID: native.spine[1].resource.id)
        else { throw ReaderFailure.storage("The native MOBI6 reader did not resolve the old citation.") }
        precondition((second.text.string as NSString).substring(with: NSRange(cited)) == destination as? String)

        let start = ReaderEPUBSpineSelection.Point(section: 0, offset: 1)
        let end = ReaderEPUBSpineSelection.Point(section: 1, offset: "The destination".utf16.count)
        let crossChapter = try ReaderEPUBSpineSelection.location(from: end, to: start, in: native, revision: book.id)!
        precondition(crossChapter.content.translationText == "afé.\nNext topic\nThe destination")
        precondition(crossChapter.location.spineID == "mobi6:1:0" && crossChapter.location.epubRangeEnd?.spineID == location.spineID)
        let mark = ReaderTextMark(bookID: book.id, location: crossChapter.location, color: .yellow, note: "Cross-chapter MOBI6")
        try await library.saveTextMark(mark)
        let pending = try await library.pendingCloudChanges()
        let upload = pending.first { $0.kind == .textMark && $0.id == mark.id }!
        _ = try await peer.applyCloudCatalogPage([.init(change: upload, systemFields: Data([2]))],
                                                account: "mobi", checkpoint: Data([2]))
        let replica = try await peer.textMarks(for: book.id)
        precondition(replica == [mark])
        let restored = try ReaderEPUBSpineSelection.resolve(replica[0].location, in: native, revision: book.id)!
        precondition(restored.text == "afé.\nNext topic\n\nThe destination")
        precondition(restored.bounds?[.start] == start && restored.bounds?[.end] == end)
        precondition(!layout.selectionRects(for: restored.range(in: 1)!, onPage: 0).isEmpty)

        for (name, offset, value) in [("Unsupported Encoding", 28, 42), ("Unsupported Compression", 0, 9),
                                      ("Unsupported Version", 36, 9), ("Protected Legacy", 12, 2)] {
            var damaged = fixture
            write(value, at: firstOffset + offset, width: offset < 16 ? 2 : 4, in: &damaged)
            let file = folder.appending(path: "\(name).mobi")
            try damaged.write(to: file)
            do {
                _ = try await library.importBook(from: file)
                preconditionFailure("An unsupported Kindle file reached the library")
            } catch ReaderFailure.unsupportedKindleEncoding where offset == 28 {
            } catch ReaderFailure.unsupportedKindleCompression where offset == 0 {
            } catch ReaderFailure.unsupportedKindleVersion where offset == 36 {
            } catch ReaderFailure.protectedBook where offset == 12 {}
        }
        let remaining = try await library.snapshot()
        precondition(remaining.books.map(\.id) == [book.id])
        let files = try FileManager.default.contentsOfDirectory(atPath: original.deletingLastPathComponent().path)
        precondition(files == ["\(book.id).mobi"])
        print("MOBI6 code page, byte-offset links, cloud replica and native restoration of a WebKit bookmark passed")

        try await checkNativeKindleRecords(in: folder, header: fixture.subdata(in: firstOffset..<(firstOffset + titleOffset + title.count)))
        if let converter = ProcessInfo.processInfo.environment["SYNOMANCER_READER_EBOOK_CONVERT"] {
            try await checkConvertedMOBI(in: folder, converter: converter)
        }
        if let fixtures = ProcessInfo.processInfo.environment["SYNOMANCER_READER_MOBI6_FIXTURES"] {
            try await checkArchivedMOBI6Samples(in: URL(fileURLWithPath: fixtures, isDirectory: true), to: folder)
        }
    }

    @MainActor
    private static func checkNativeKindleRecords(in folder: URL, header: Data) async throws {
        func write(_ value: Int, width: Int = 4, at index: Int, to bytes: inout Data) {
            for offset in 0..<width {
                bytes[index + offset] = UInt8(truncatingIfNeeded: value >> ((width - 1 - offset) * 8))
            }
        }
        func makeFile(header: Data, records: [Data]) -> Data {
            let count = records.count + 1
            var bytes = Data(repeating: 0, count: 78 + count * 8 + 2)
            bytes.replaceSubrange(60..<68, with: "BOOKMOBI".utf8)
            write(count, width: 2, at: 76, to: &bytes)
            for (index, payload) in ([header] + records).enumerated() {
                write(bytes.count, at: 78 + 8 * index, to: &bytes)
                bytes.append(payload)
            }
            return bytes
        }
        var compressedHeader = header
        let unicode = Array("船".utf8)
        let before = Data("<html><body><p>AAAA a ".utf8)
        let after = Data("已到港。</p></body></html>".utf8)
        let close = Data("已到港。".utf8)
        let expected = before + Data(unicode) + after
        write(2, width: 2, at: 0, to: &compressedHeader)
        write(expected.count, at: 4, to: &compressedHeader)
        write(2, width: 2, at: 8, to: &compressedHeader)
        write(65001, at: 28, to: &compressedHeader)
        write(3, at: 240, to: &compressedHeader)

        var first = Data("<html><body><p>A".utf8)
        // Overlapping backreference, space-plus-letter, a literal chunk, then the overlap trailer.
        first.append(contentsOf: [0x80, 0x08, 0xE1, 0x20, 1, unicode[0], unicode[1], unicode[2], 2])
        first.append(Data(repeating: 0, count: 128))
        first.append(contentsOf: [0x81, 0x02]) // A 130-byte trailer with a two-byte length.
        var second = Data([2, unicode[1], unicode[2]])
        for chunk in stride(from: 0, to: close.count, by: 8) {
            let end = min(chunk + 8, close.count)
            second.append(UInt8(end - chunk))
            second.append(close[chunk..<end])
        }
        second.append(contentsOf: "</p></body></html>".utf8)
        second.append(contentsOf: [0, 0x81])
        let nativeURL = folder.appending(path: "Native PalmDOC.mobi")
        let bytes = makeFile(header: compressedHeader, records: [first, second])
        try bytes.write(to: nativeURL)
        let native = try ReaderKindleFile(file: nativeURL)
        var raw = Data()
        var ranges: [Range<Int>] = []
        try native.readTextRecords { range, bytes in
            ranges.append(range)
            raw.append(bytes)
        }
        let split = before.count + 1
        precondition(ranges == [0..<split, split..<expected.count] && raw == expected)
        precondition(native.encoding.decode(raw).contains("船已到港。"))

        let library = ReaderLibrary(root: folder.appending(path: "Native Records"))
        let imported = try await library.importBook(from: nativeURL)
        precondition(imported.title == "Legacy Edition" && imported.format == .mobi)
        let tableLimit = 78 + 3 * 8
        var badTable = bytes
        write(tableLimit - 1, at: 86, to: &badTable)
        let malformed: [(String, Data)] = [
            ("Unordered Palm records", badTable),
            ("Invalid PalmDOC distance", makeFile(header: compressedHeader, records: [Data([0x80, 0, 0, 0x81]), second])),
            ("Truncated trailing entries", makeFile(header: compressedHeader, records: [first, Data([0x83])])),
            ("Truncated final text", makeFile(header: compressedHeader, records: [first, Data([0, 0x81])])),
        ]
        for (name, bytes) in malformed {
            let url = folder.appending(path: "\(name).mobi")
            try bytes.write(to: url)
            do {
                _ = try await library.importBook(from: url)
                preconditionFailure("Invalid Kindle records were imported: \(name)")
            } catch ReaderFailure.damagedKindleBook {}
        }
        let snapshot = try await library.snapshot()
        precondition(snapshot.books.map(\.id) == [imported.id])

        let markup = """
        <html><head><guide><reference type="toc" filepos="XXXXXXXXXX" /></guide></head><body>
        <p>船先到。<a FILEPOS=YYYYYYYYYY>Jump to part</a> <a filepos=ZZZZZZZZZZ>Broken link</a></p>
        <!-- <mbp:pagebreak/> <a filepos=0000000000>Ignore this link</a> -->
        <script>let dummy = '<pagebreak/>';</script>
        <MBP:PAGEBREAK data-note=">"/>
        <p id="chapter-main">乙节正文。A &amp;word.</p>
        <pagebreak/>
        <div id="toc"><p><a filepos="YYYYYYYYYY">Second part</a></p>
        <blockquote><p><a href="filepos:WWWWWWWWWW">After entity</a></p></blockquote></div>
        <mbp:pagebreak/><a></a>
        </body></html>
        """
        let template = Data(markup.utf8)
        let chapterTag = template.range(of: Data("<p id=\"chapter-main\">".utf8))!.lowerBound
        let contentsTag = template.range(of: Data("<div id=\"toc\">".utf8))!.lowerBound
        let brokenAddress = template.range(of: Data("船".utf8))!.lowerBound + 1
        let entity = template.range(of: Data("&amp;".utf8))!
        let text = [("XXXXXXXXXX", contentsTag), ("YYYYYYYYYY", chapterTag + 5),
                    ("ZZZZZZZZZZ", brokenAddress), ("WWWWWWWWWW", entity.lowerBound + 3)]
            .reduce(markup) { $0.replacingOccurrences(of: $1.0, with: String(format: "%010d", $1.1)) }
        let mobipocket = Data(text.utf8)
        let delimiter = mobipocket.range(of: Data("<MBP:PAGEBREAK".utf8))!.lowerBound
        var plainHeader = header
        write(1, width: 2, at: 0, to: &plainHeader)
        write(mobipocket.count, at: 4, to: &plainHeader)
        write(3, width: 2, at: 8, to: &plainHeader)
        write(65001, at: 28, to: &plainHeader)
        write(0, at: 240, to: &plainHeader)
        let indexURL = folder.appending(path: "Cross Record Book.mobi")
        try makeFile(header: plainHeader, records: [Data(mobipocket.prefix(brokenAddress)),
            Data(mobipocket[brokenAddress..<(delimiter + 6)]), Data(mobipocket.suffix(from: delimiter + 6))]).write(to: indexURL)
        try checkNativeMOBI6Navigation(indexURL, expectedChapterStart: delimiter)

        // The long code exercises the slow lookup table and decodes a recursive phrase.
        let prefixStart = 24
        let boundsStart = prefixStart + 4 * 256
        var huff = Data(repeating: 0, count: boundsStart + 32 * 8)
        huff.replaceSubrange(0..<4, with: "HUFF".utf8)
        write(prefixStart, at: 4, to: &huff)
        write(prefixStart, at: 8, to: &huff)
        write(boundsStart, at: 12, to: &huff)
        for prefix in 0..<256 { write((prefix << 8) | 0x88, at: prefixStart + 4 * prefix, to: &huff) }
        write(8, at: prefixStart, to: &huff)
        write(1, at: boundsStart + 7 * 8, to: &huff)
        write(1, at: boundsStart + 8 * 8 + 4, to: &huff)
        var cdic = Data(repeating: 0, count: 20)
        cdic.replaceSubrange(0..<4, with: "CDIC".utf8)
        write(16, at: 4, to: &cdic)
        write(2, at: 8, to: &cdic)
        write(1, at: 12, to: &cdic)
        write(4, width: 2, at: 16, to: &cdic)
        write(8, width: 2, at: 18, to: &cdic)
        cdic.append(contentsOf: [0x80, 2, 0x4F, 0x4B, 0, 1, 1])
        let decoder = try ReaderKindleCompression(.huffman, dictionaryCount: 2) { [huff, cdic][$0] }
        let unpacked = try decoder.decode(Data([0, 0, 1]))
        precondition(unpacked == Data("OKOK".utf8))
        cdic[22] = 0
        cdic[23] = 0
        cdic[20] = 0
        let cycling = try ReaderKindleCompression(.huffman, dictionaryCount: 2) { [huff, cdic][$0] }
        do {
            _ = try cycling.decode(Data([1]))
            preconditionFailure("Cyclic HUFF/CDIC dictionary was accepted")
        } catch ReaderFailure.damagedKindleBook {}
        print("Native UTF-8 across records, PalmDOC backreferences, trailers, malformed table and HUFF/CDIC recursion passed")

        if let fixtures = ProcessInfo.processInfo.environment["SYNOMANCER_READER_KINDLE_FIXTURES"] {
            try await checkKindleGenText(in: URL(fileURLWithPath: fixtures, isDirectory: true), library: library)
        }
    }

    private static func checkNativeMOBI6Navigation(_ file: URL, expectedChapterStart: Int) throws {
        let publication = try ReaderMOBI6Publication(file: ReaderKindleFile(file: file))
        precondition(publication.spine.count == 4 && publication.spine[1].resource.id == "mobi6:1:\(expectedChapterStart)")
        precondition(publication.spine.map(\.isLinear) == [true, true, true, false])
        let outline = try publication.navigation().contents
        precondition(outline.map(\.title) == ["Second part"] && outline[0].children.map(\.title) == ["After entity"])
        let first = try publication.chapter(at: 0)
        let next = try publication.chapter(at: 1)
        precondition(first.text.string.contains("船先到。") && first.text.string.contains("Broken link"))
        precondition(first.elements.filter { $0.link != nil }.count == 1)
        guard case let .book(link)? = first.elements.first(where: { $0.link != nil })?.link,
              let entity = outline[0].children[0].target, let offset = next.offset(for: entity) else {
            preconditionFailure("Missing native MOBI6 link")
        }
        precondition(outline[0].target == link && next.offset(for: link) == 0)
        let text = next.text.string as NSString
        precondition(text.substring(from: offset) == "word." && text.substring(to: offset).hasSuffix("&"))
        print("MOBI6 record boundaries, nested guide TOC, invalid links and entity-safe filepos passed")
    }

    @MainActor
    private static func checkArchivedMOBI6Samples(in source: URL, to scratch: URL) async throws {
        let cp1252 = source.appending(path: "sample-cp1252.mobi")
        let book = try ReaderKindleFile(file: cp1252)
        precondition(!book.usesKF8 && book.encoding == .windows1252)
        let sample = try ReaderMOBI6Publication(file: book)
        let first = try sample.chapter(at: 0)
        precondition(sample.spine.count == 3 && first.text.string.contains("This is a sample for testing libmobi project."))
        var images = 0
        for index in sample.spine.indices {
            let chapter = try sample.chapter(at: index)
            for image in chapter.elements.compactMap(\.image) {
                if let data = try sample.data(for: image), CGImageSourceCreateWithData(data as CFData, nil) != nil {
                    images += 1
                }
            }
        }
        precondition(images > 0)
        var hybrid = try Data(contentsOf: source.appending(path: "sample-unicode-huffdic.mobi"))
        func word(_ offset: Int) -> Int { hybrid[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) } }
        let header = word(78)
        let exth = header + 16 + word(header + 20)
        let end = exth + word(exth + 4)
        var boundary = exth + 12
        while boundary + 12 <= end, word(boundary) != 121 {
            let length = word(boundary + 4)
            precondition(length >= 8)
            boundary += length
        }
        precondition(boundary + 12 <= end && word(boundary) == 121)
        // Exercise the same KindleGen MOBI6 records in a standalone test copy.
        hybrid.replaceSubrange(boundary + 8..<boundary + 12, with: [0xFF, 0xFF, 0xFF, 0xFF])
        let old = scratch.appending(path: "KindleGen Legacy HUFF.mobi")
        try hybrid.write(to: old)
        let original = try ReaderKindleFile(file: old)
        precondition(!original.usesKF8)
        var hash = SHA256()
        try original.readTextRecords { _, record in hash.update(data: record) }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        precondition(digest == "5b71c8e745d6a9d0e7d2df6913722dee4d02b88eddc985122365598b0fb9c003")
        let huff = try ReaderMOBI6Publication(file: original)
        let opening = try huff.chapter(at: 0)
        precondition(huff.spine.count == 3 && opening.text.string.contains("This is a sample for testing libmobi project."))
        print("Published Mobipocket CP1252 illustrations and KindleGen legacy HUFF/CDIC markup passed")
    }

    @MainActor
    private static func checkKindleGenText(in folder: URL, library: ReaderLibrary) async throws {
        // The two KindleGen files use different KF8 markup. Hashes were produced
        // independently using calibre's HuffReader and the uncompressed record payloads.
        let fixtures = [
            ("sample-unicode-huffdic.mobi", 108_331, "3da1a1c2e82fd0d257f4ca8208827564ed3e2fdbc9195963ce537483e777595d",
             "4811c6e4bac8d51c610f945c69a9d0fa9c4988023ecd102ecabe071271b5ae33"),
            ("sample-unicode-uncompressed.mobi", 108_333, "b3afb3edbd270ad024004792fc6c3c424c9fe545eb1f0638e303f990d0cf5e83",
             "cf8756295c0b98c502fc56d0ffcf9b8c3ae4a88577b3c7632bfc768bfd749c09"),
        ]
        for (name, size, expected, firstHash) in fixtures {
            let url = folder.appending(path: name)
            let file = try ReaderKindleFile(file: url)
            precondition(file.format == .mobi && file.usesKF8 && file.headerRecord > 0)
            var hasher = SHA256()
            var end = 0
            try file.readTextRecords { range, bytes in
                precondition(range.lowerBound == end && range.count == bytes.count)
                end = range.upperBound
                hasher.update(data: bytes)
            }
            let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            precondition(end == size && hash == expected, "KindleGen record mismatch for \(name), \(end) bytes, \(hash)")
            let book = try ReaderKF8Publication(file: file)
            precondition(book.sections.count == 2 && book.outline.count == 2)
            try checkKF8Chapter(book, at: 0, hash: firstHash)
            try checkKF8Chapter(book, at: 1, hash: "327f4d9d948ae8500e71a53eb1da5f1e73a190d69f5e0c0502c4e32b45cf7460")
            let reflow = try ReaderKF8ReflowPublication(file: url)
            let chapter = try reflow.chapter(at: 0)
            let passage = (chapter.text.string as NSString).range(of: "This is a sample for testing libmobi project.")
            precondition(passage.location != NSNotFound)
            let range = passage.location..<NSMaxRange(passage)
            let anchor = ReaderEPUBAnchor.location(in: chapter, range: range, revision: "kindlegen",
                                                   spineID: reflow.spine[0].resource.id, sectionCount: reflow.spine.count)
            precondition(anchor?.kf8Source?.end != nil)
            precondition(anchor.flatMap { ReaderEPUBAnchor.resolve($0, in: chapter, revision: "kindlegen") } == range)
            let imported = try await library.importBook(from: url)
            precondition(imported.format == .mobi)
        }
        print("KindleGen KF8 HUFF/CDIC, uncompressed records and reconstructed chapters matched independent extraction")
    }

    private static func checkKF8Chapter(_ book: ReaderKF8Publication, at index: Int, hash: String) throws {
        let chapter = try book.chapter(at: index)
        let digest = SHA256.hash(data: chapter.bytes).map { String(format: "%02x", $0) }.joined()
        precondition(hash == digest, "KF8 reconstructed chapter \(index) has SHA-256 \(digest)")
    }

    private static func checkLargeNativeKF8(_ url: URL) throws {
        guard url.lastPathComponent == "kf8-30mib.azw3" else { return }
        let book = try ReaderKF8Publication(file: ReaderKindleFile(file: url))
        precondition(book.sections.count == 81 && book.outline.count == 80)
        precondition(book.outline.first?.title == "Field notes 001" && book.outline.last?.title == "Field notes 080")
        try checkKF8Chapter(book, at: 80, hash: "ed03723d8cc83cca08f9b9126ddebc69f63cd4d8225454cfa5a8b2384e155d07")
        try checkKF8Chapter(book, at: 0, hash: "001e5dab09214311db308582fcb963f6762188df56e23b7fb0d42a4cb3bd22c6")
        print("30 MiB KF8 read both ends on demand with exact chapter bytes and all 80 outline entries")

        let publication = try ReaderKF8ReflowPublication(file: url)
        let first = try publication.chapter(at: 0)
        let middle = try publication.chapter(at: 1)
        let last = try publication.chapter(at: 2)
        let opening = "Report 1.16."
        let ending = "Report 3.1."
        let firstMatch = (first.text.string as NSString).range(of: opening)
        let lastMatch = (last.text.string as NSString).range(of: ending)
        precondition(firstMatch.location != NSNotFound && lastMatch.location != NSNotFound, "The KF8 fixture text changed")
        let start = ReaderEPUBSpineSelection.Point(section: first.spineIndex, offset: firstMatch.location)
        let end = ReaderEPUBSpineSelection.Point(section: last.spineIndex, offset: NSMaxRange(lastMatch))
        let selection = try ReaderEPUBSpineSelection.location(from: end, to: start, in: publication, revision: "kf8-edition")!
        let forward = try ReaderEPUBSpineSelection.location(from: start, to: end, in: publication, revision: "kf8-edition")!
        precondition(selection.location == forward.location)
        let expected = (first.text.string as NSString).substring(from: start.offset) + "\n\n" + middle.text.string
            + "\n\n" + (last.text.string as NSString).substring(to: end.offset)
        precondition(selection.content.text == expected && selection.content.fragments.map(\.section) == [0, 1, 2])
        precondition(selection.content.translationText.hasPrefix(opening) && selection.content.translationText.hasSuffix(ending))
        let rawFirst = try book.chapter(at: start.section)
        let rawLast = try book.chapter(at: end.section)
        let rawStart = rawFirst.bytes.range(of: Data(opening.utf8))!.lowerBound
        let rawEnd = rawLast.bytes.range(of: Data(ending.utf8))!.upperBound
        let source = selection.location.kf8Source!
        let endSource = selection.location.epubRangeEnd!.kf8Source!
        precondition(source.start == rawFirst.source(at: rawStart, affinity: .after) && source.end == nil)
        precondition(endSource == rawLast.source(at: rawEnd, affinity: .before))
        let saved = try JSONDecoder().decode(ReaderLocation.self, from: JSONEncoder().encode(selection.location))
        let restored = try ReaderEPUBSpineSelection.resolve(saved, in: publication, revision: "kf8-edition")!
        precondition(restored.text == expected && restored.bounds?[.start] == start && restored.bounds?[.end] == end)
        var damaged = saved
        damaged.epubRangeEnd?.kf8Source = .init(originalByte: endSource.originalByte + 1, fragmentID: endSource.fragmentID,
                                               byteInPart: endSource.byteInPart + 1)
        let mismatched = try ReaderEPUBSpineSelection.resolve(damaged, in: publication, revision: "kf8-edition")
        precondition(mismatched == nil)
        print("Native KF8 cross-chapter selection verified both original byte endpoints and the full excerpt")
    }

    private static func checkMOBIOfflineRestore(_ file: URL, root: URL, isLegacy: Bool) async throws {
        func publication(at url: URL) throws -> any ReaderReflowPublication {
            if isLegacy { return try ReaderMOBI6Publication(file: ReaderKindleFile(file: url)) }
            return try ReaderKF8ReflowPublication(file: url)
        }

        let source = ReaderLibrary(root: root.appending(path: "Source"))
        let book = try await source.importBook(from: file)
        let original = try Data(contentsOf: file)
        precondition(book.format == .mobi)
        let sourcePublication = try publication(at: file)
        let phrase = "中文与 English 排版样本。"
        let chapters = try sourcePublication.spine.indices.map { try sourcePublication.chapter(at: $0) }
        guard let chapter = chapters.first(where: { $0.text.string.contains(phrase) }) else {
            preconditionFailure("The MOBI fixture did not contain its original paragraph")
        }
        let match = (chapter.text.string as NSString).range(of: phrase)
        let range = match.location..<(match.location + match.length)
        let point = range.lowerBound..<range.lowerBound
        let spineID = sourcePublication.spine[chapter.spineIndex].resource.id
        let position = ReaderEPUBAnchor.location(in: chapter, range: point, revision: book.id, spineID: spineID,
                                                   sectionCount: sourcePublication.spine.count)!
        let selection = ReaderEPUBAnchor.location(in: chapter, range: range, revision: book.id, spineID: spineID,
                                                    sectionCount: sourcePublication.spine.count)!
        let bookmark = ReaderBookmark(bookID: book.id, location: selection, title: "Original paragraph")
        let mark = ReaderTextMark(bookID: book.id, location: selection, color: .blue, note: "Offline annotation")
        _ = try await source.savePosition(position, for: book.id, reachedEnd: false)
        try await source.addBookmark(bookmark)
        try await source.saveTextMark(mark)
        try await source.confirmCloudOriginal(book.generation)

        let peer = ReaderLibrary(root: root.appending(path: "Peer"))
        let changes = try await source.pendingCloudChanges().map { ReaderRemoteRecord(change: $0, systemFields: Data([1])) }
        _ = try await peer.applyCloudCatalogPage(changes, account: "mobi", checkpoint: Data([1]))
        let cloudOnly = try await peer.snapshot()
        precondition(cloudOnly.localBooks.isEmpty && cloudOnly.bookmarks == [bookmark])
        guard let received = cloudOnly.books.first else { preconditionFailure("The MOBI cloud book was missing") }
        _ = try await peer.installCloudFile(file, for: received)
        try await peer.removeDownloadedFile(received)
        let evicted = try await peer.snapshot()
        precondition(evicted.localBooks.isEmpty && evicted.books.first?.location == position)
        let downloaded = try await peer.installCloudFile(file, for: received)
        let downloadedBytes = try Data(contentsOf: downloaded)
        precondition(downloadedBytes == original)

        let frozen = try await peer.freezeBackup()
        let archive = try await ReaderBackupArchive.create(from: frozen)
        let contents = try ReaderBackupArchive.read(archive.url)
        precondition(contents.catalog.files.map(\.fingerprint) == [book.id])
        let restoredLibrary = ReaderLibrary(root: root.appending(path: "Restored"))
        let preview = try await restoredLibrary.previewRestore(contents)
        try await restoredLibrary.restoreBackup(preview, replaceConflicts: false)
        let restored = try await restoredLibrary.snapshot()
        guard let restoredBook = restored.books.first, let restoredPosition = restoredBook.location,
              let restoredBookmark = restored.bookmarks.first else {
            preconditionFailure("The MOBI backup lost its reading location or bookmark")
        }
        let marks = try await restoredLibrary.textMarks(for: book.id)
        precondition(restoredPosition == position && restoredBookmark == bookmark && marks == [mark])
        let restoredFile = try await restoredLibrary.file(for: restoredBook)
        let restoredBytes = try Data(contentsOf: restoredFile)
        precondition(restoredBytes == original)
        let parsed = try publication(at: restoredFile)
        let restoredChapter = try parsed.chapter(at: chapter.spineIndex)
        precondition(parsed.spine[restoredChapter.spineIndex].resource.id == spineID)
        precondition(ReaderEPUBAnchor.resolve(restoredPosition, in: restoredChapter, revision: book.id) == point)
        precondition(ReaderEPUBAnchor.resolve(restoredBookmark.location, in: restoredChapter, revision: book.id) == range)
        precondition(ReaderEPUBAnchor.resolve(marks[0].location, in: restoredChapter, revision: book.id) == range)
        let layout = try ReaderEPUBLayout(package: parsed, chapter: restoredChapter,
            configuration: .init(viewport: CGSize(width: 410, height: 460), appearance: .init(textSize: 150, columns: .single)))
        let page = layout.pageIndex(forLogicalOffset: point.lowerBound)!
        precondition(layout.visibleText(onPage: page).contains(phrase))
        precondition(!layout.selectionRects(for: range, onPage: page).isEmpty)
        print("MOBI \(isLegacy ? "legacy" : "hybrid") re-download and backup preserved the original bytes, native reading location, bookmark and annotation")
    }

    @MainActor
    private static func checkConvertedMOBI(in folder: URL, converter: String) async throws {
        let sample = try makeEPUB(in: folder, name: "Kindle Conversion", chapterMarkup: """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>样章</title></head>
            <body><h1>样章</h1><p>中文与 English 排版样本。</p><img src="cover.png" alt="Sample illustration"/></body></html>
            """)
        let library = ReaderLibrary(root: folder.appending(path: "Converted"))
        var validIDs = Set<String>()
        for variant in ["old", "both", "new"] {
            let file = folder.appending(path: "\(variant).mobi")
            let conversion = Process()
            conversion.executableURL = URL(fileURLWithPath: converter)
            conversion.arguments = [sample.path, file.path, "--mobi-file-type", variant]
            conversion.standardOutput = FileHandle.nullDevice
            try conversion.run()
            conversion.waitUntilExit()
            precondition(conversion.terminationStatus == 0, "Could not generate \(variant) MOBI")
            let book = try await library.importBook(from: file)
            precondition(book.format == (variant == "new" ? .azw3 : .mobi))
            precondition(book.coverPreview.map(ReaderPublicationMetadata.isDisplayableCover) == true)
            validIDs.insert(book.id)
            let managed = try await library.file(for: book)
            if variant == "old" {
                let native = try ReaderMOBI6Publication(file: ReaderKindleFile(file: managed))
                let chapters = try native.spine.indices.map { try native.chapter(at: $0) }
                let content = chapters.filter { $0.text.string.contains("中文与 English 排版样本。") }
                precondition(content.count == 1)
                guard let image = content[0].elements.compactMap(\.image).first, image.path.hasPrefix("recindex:"),
                      let asset = try native.data(for: image) else { preconditionFailure("Missing native MOBI6 illustration") }
                precondition(CGImageSourceCreateWithData(asset as CFData, nil) != nil)
                let layout = try ReaderEPUBLayout(package: native, chapter: content[0],
                    configuration: .init(viewport: .init(width: 430, height: 510), appearance: .init(columns: .single)))
                precondition(layout.pages.indices.contains { layout.visibleText(onPage: $0).contains("中文与 English") })
            } else {
                let native = try ReaderKF8Publication(file: ReaderKindleFile(file: managed))
                let reflow = try ReaderKF8ReflowPublication(file: managed)
                var images: [String] = []
                for index in native.sections.indices {
                    let document = try native.chapter(at: index).markup()
                    if document.rawText.contains("中文与 English 排版样本。"),
                       let image = document.firstDescendant(where: { $0.name == "img" })?.attributes["src"] {
                        images.append(image)
                    }
                }
                precondition(images.count == 1)
                let resource = try native.resource(for: images[0])
                precondition(resource.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) } != nil)
                let image = ReaderEPUBReference(path: images[0])
                let reflowResource = try reflow.data(for: image)
                precondition(reflowResource == resource)
                do {
                    _ = try reflow.data(for: image, limit: 1)
                    preconditionFailure("KF8 image ignored the layout resource limit")
                } catch ReaderFailure.publicationResourceLimit {}
            }
            if variant != "new" {
                try await checkMOBIOfflineRestore(file, root: folder.appending(path: "Offline " + variant),
                                                  isLegacy: variant == "old")
            }
            let browser = try await openPublicationFixture(managed, revision: book.id)
            let check = try await browser.callAsyncJavaScript("""
                const view = document.querySelector('foliate-view');
                const mobi = view.book.mobi;
                if (mobi.headers.mobi.version !== version) return 'wrong body branch';
                const matches = [];
                for (const [index, section] of view.book.sections.entries()) {
                    const document = await section.createDocument?.();
                    if (document?.body.textContent.includes('中文与 English 排版样本。')) matches.push(index);
                }
                if (matches.length !== 1) return 'body missing or repeated';
                await view.renderer.goTo({ index: matches[0], anchor: 0 });
                const visible = view.renderer.getContents().find(c => c.index === matches[0])?.doc
                return visible?.querySelector('img')?.src.startsWith('blob:') ? 'ok' : 'illustration missing';
                """, arguments: ["version": variant == "old" ? 6 : 8], in: nil, contentWorld: .page)
            precondition(check as? String == "ok", "MOBI \(variant): \(String(describing: check))")
            if variant == "new" {
                let alias = folder.appending(path: "Same Bytes.azw3")
                try FileManager.default.copyItem(at: file, to: alias)
                let duplicate = try await library.importBook(from: alias)
                precondition(duplicate.id == book.id && duplicate.format == .azw3)
                var damaged = try Data(contentsOf: file)
                func word(_ offset: Int) -> Int {
                    damaged[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
                }
                let header = word(78)
                let skeleton = word(header + 252)
                let dataRecord = word(78 + (skeleton + 1) * 8)
                let firstIDXTEntry = dataRecord + word(dataRecord + 20) + 4
                damaged[firstIDXTEntry] = 0xFF
                damaged[firstIDXTEntry + 1] = 0xFF
                let broken = folder.appending(path: "Invalid IDXT Entry.azw3")
                try damaged.write(to: broken)
                do {
                    _ = try await library.importBook(from: broken)
                    preconditionFailure("A KF8 chapter index with an out-of-range IDXT entry reached the library")
                } catch ReaderFailure.damagedKindleBook {}
            }
            if variant == "both" {
                let bytes = try Data(contentsOf: file)
                func word(_ offset: Int) -> Int {
                    bytes[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
                }
                let first = word(78)
                let endOfHeader = first + 16 + word(first + 20)
                var field = endOfHeader + 12
                let endOfRecord = word(86)
                while field + 12 <= endOfRecord, word(field) != 121 {
                    let length = word(field + 4)
                    precondition(length >= 8)
                    field += length
                }
                precondition(field + 12 <= endOfRecord && word(field) == 121)
                let second = word(78 + word(field + 8) * 8)
                for (name, offset, value) in [
                    ("Missing Second Header", field + 8, UInt8(127)),
                    ("Protected Second Body", second + 13, UInt8(2)),
                    ("Protected First Body", first + 13, UInt8(2)),
                ] {
                    var modified = bytes
                    modified[offset] = value
                    let broken = folder.appending(path: "\(name).mobi")
                    try modified.write(to: broken)
                    do {
                        _ = try await library.importBook(from: broken)
                        preconditionFailure("A damaged or protected mixed book reached the library")
                    } catch ReaderFailure.protectedBook where value == 2 {
                    } catch ReaderFailure.damagedKindleBook where value == 127 {}
                }
            }
        }
        let final = try await library.snapshot()
        precondition(Set(final.books.map(\.id)) == validIDs && final.localBooks.count == 3)
        print("Calibre MOBI6, mixed KF8, illustrations, extension deduplication and protection checks passed")
    }

    @MainActor
    private static func checkGroupedOutline(in root: URL) async throws {
        let lists = """
            <nav epub:type="toc"><ol><li><span>Part One</span><ol>
              <li><a href="chapter.xhtml">Chapter</a></li>
              <li><a href="chapter.xhtml#second"><img alt="Chapter" src="cover.png"/></a></li>
            </ol></li></ol></nav>
            <nav epub:type="page-list"><ol><li><a href="chapter.xhtml">i</a></li><li><a href="notes.xhtml">ii</a></li></ol></nav>
            """
        let padding = String(repeating: "<p>Enough text to separate the two headings.</p>", count: 140)
        let chapter = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter</title></head><body>"
            + "<h1>Beginning</h1>" + padding + "<h2 id=\"second\">Second</h2>" + padding + "</body></html>"
        let next = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Next</title></head><body>Continuation</body></html>"
        let file = try makeEPUB(in: root, name: "Grouped Outline", chapterMarkup: chapter, notesMarkup: next,
                                notesLinear: true, navigationLists: lists)
        let native = try ReaderEPUBPackage(file: file).navigation()
        precondition(native.contents.first?.title == "Part One" && native.contents.first?.target == nil)
        precondition(native.contents.first?.children.map(\.title) == ["Chapter", "Chapter"])
        precondition(native.contents.first?.children.last?.target?.fragment == "second")
        precondition(native.pages.map(\.title) == ["i", "ii"])
        let capture = OpenCapture()
        let browser = try await openPublicationFixture(file, handler: capture)
        precondition(capture.location != nil)
        let result = try await browser.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            const group = view.book.toc[0], [first, second] = group.subitems;
            if (group.href || group.label !== 'Part One' || first.label !== second.label || second.label !== 'Chapter')
                return 'group hierarchy or image alternative missing';
            if (first.id === second.id || view.lastLocation.tocItem?.id !== first.id) return 'first chapter';
            await window.reader.navigate('location', second.href);
            if (view.lastLocation.tocItem?.id !== second.id) return 'same-name fragment';
            await window.reader.navigate('location', 'notes.xhtml');
            if (view.lastLocation.tocItem?.id !== second.id || view.lastLocation.pageItem?.label !== 'ii')
                return 'unlisted continuation or original page';
            return 'ok';
            """, in: nil, contentWorld: .page)
        precondition(result as? String == "ok", "Grouped outline: \(String(describing: result))")
        print("EPUB text-only outline groups, accessible image labels, same-name chapter navigation and print pages passed")
    }

    @MainActor
    private static func checkChapterResume(in root: URL) async throws {
        let paragraphs = (0..<160).map { "<p>Paragraph \($0). A new passage for each page.</p>" }.joined()
        let chapter = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>First</title></head><body>"
            + paragraphs + "<!--" + String(repeating: "x", count: 240_000) + "--></body></html>"
        let appendix = "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>End</title></head><body>End</body></html>"
        let file = try makeEPUB(in: root, name: "Chapter Resume", chapterMarkup: chapter, notesMarkup: appendix, notesLinear: true)
        let stale: [String: Any] = ["resource": "chapter.xhtml", "publicationRevision": "old",
                                    "quote": "A passage removed from this edition", "sectionProgression": 0.55, "progression": 1]
        for flow in ["paginated", "scrolled"] {
            let capture = OpenCapture()
            let browser = try await openPublicationFixture(file, handler: capture, position: stale, flow: flow)
            guard let location = capture.location, let fraction = location.sectionProgression,
                  location.resource == "chapter.xhtml", abs(fraction - 0.55) < 0.05,
                  capture.restored == false, location.reachedPublicationEnd == false else {
                preconditionFailure("Approximate \(flow) resume: \(String(describing: capture.location))")
            }
            let result = try await browser.callAsyncJavaScript("""
                const view = document.querySelector('foliate-view');
                await view.goTo(1);
                if (await window.reader.goToAnchor(stale, false) != null || view.lastLocation.section.current !== 1)
                    return 'unresolved bookmark accepted';
                if (!(await window.reader.goToAnchor(stale, false, true))?.approximate || view.lastLocation.section.current !== 0
                    || Math.abs(view.lastLocation.sectionProgression - stale.sectionProgression) >= 0.05)
                    return 'active chapter-relative resume failed';
                const unknown = { ...stale, resource: 'missing.xhtml' };
                if (!(await window.reader.goToAnchor(unknown, false, true))?.approximate || view.lastLocation.section.current !== 1)
                    return 'active whole-book resume failed';
                const unavailable = { ...unknown, progression: 2 };
                if (await window.reader.goToAnchor(unavailable, false, true) != null || view.lastLocation.section.current !== 1)
                    return 'invalid progress moved the viewport';
                await view.goTo({index: 0, sectionProgression: 1});
                if (view.lastLocation.reachedPublicationEnd || view.lastLocation.sectionProgression < .999)
                    return 'incorrect first chapter end';
                if (flow === 'paginated' && view.lastLocation.fraction < .999) return 'fixture did not reach rounding threshold';
                await view.goTo(1);
                if (!view.lastLocation.reachedPublicationEnd) return 'missed the final page';
                return 'ok';
                """, arguments: ["stale": stale, "flow": flow], in: nil, contentWorld: .page)
            precondition(result as? String == "ok", "\(flow) resume: \(String(describing: result))")
        }
        let withFootnotes = try makeEPUB(in: root, name: "Legacy Resume", chapterMarkup: chapter, notesMarkup: appendix)
        let capture = OpenCapture()
        let browser = try await openPublicationFixture(withFootnotes, handler: capture, position: ["progression": 1])
        precondition(capture.location?.resource == "chapter.xhtml" && capture.location?.reachedPublicationEnd == true
                     && capture.restored == false, "Legacy book-end resume landed outside the main text")
        let finishedInNotes = try await browser.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            await view.goTo(1);
            return view.lastLocation.reachedPublicationEnd;
            """, in: nil, contentWorld: .page)
        precondition(finishedInNotes as? Bool == false)
        print("EPUB chapter-relative resume, legacy positions and actual last linear page passed")
    }

    @MainActor
    private static func checkViewportResume(in root: URL) async throws {
        let opening = "A uniquely marked opening."
        let passage = "<p>\(opening)</p><p>Second line<br/>continues here. </p>"
        let filler = String(repeating: "<p>Several lines of ordinary prose to fill this chapter.</p>", count: 60)
        func markup(_ before: String) -> String {
            "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter</title></head><body>"
                + before + passage + filler + "</body></html>"
        }
        let original = try makeEPUB(in: root, name: "Original Viewport", chapterMarkup: markup(""))
        let revised = try makeEPUB(in: root, name: "Revised Viewport", chapterMarkup: markup(filler))
        var pairs = [(original, revised)]
        if let converter = ProcessInfo.processInfo.environment["SYNOMANCER_READER_EBOOK_CONVERT"] {
            pairs.append((try kindleFixture(original, converter: converter), try kindleFixture(revised, converter: converter)))
        }
        for (source, target) in pairs {
            let capture = OpenCapture()
            let first = try await openPublicationFixture(source, revision: "original", handler: capture)
            guard let saved = capture.location, let quote = saved.quote,
                  quote.hasPrefix(opening + " Second line continues here.") else {
                throw NSError(domain: "Viewport capture", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Unexpected \(source.pathExtension) excerpt: \(capture.location?.quote ?? "missing")"])
            }
            let position = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
            let reopened = OpenCapture()
            let second = try await openPublicationFixture(target, revision: "revised", handler: reopened, position: position,
                                                          flow: "scrolled", width: 480, textSize: 160)
            let visible = try await second.callAsyncJavaScript("""
                const view = document.querySelector('foliate-view');
                const doc = view.renderer.getContents()[0].doc;
                const marked = Array.from(doc.querySelectorAll('p')).find(p => p.textContent === opening);
                return !!marked && view.lastLocation.range.intersectsNode(marked);
                """, arguments: ["opening": opening], in: nil, contentWorld: .page)
            precondition(reopened.restored == true && visible as? Bool == true,
                         "The revised \(target.pathExtension) viewport missed the saved paragraph")
            withExtendedLifetime(first) {}
        }
        print("Reflowed viewport quotations restored the same paragraph after a chapter edit and font and width changes")
    }

    private static func kindleFixture(_ source: URL, converter: String) throws -> URL {
        let kindle = source.deletingPathExtension().appendingPathExtension("azw3")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: converter)
        process.arguments = [source.path, kindle.path]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0, "Could not generate the KF8 fixture")
        return kindle
    }

    @MainActor
    private final class OpenCapture: NSObject, WKScriptMessageHandler {
        var location: ReaderLocation?
        var restored: Bool?
        var selection: ReaderLocation?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? String,
                  let event = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
                  let name = event["event"] as? String, name == "opened" || name == "selection" else { return }
            let anchor = event["location"].flatMap { value -> ReaderLocation? in
                guard JSONSerialization.isValidJSONObject(value) else { return nil }
                return try? JSONDecoder().decode(ReaderLocation.self, from: JSONSerialization.data(withJSONObject: value))
            }
            if name == "opened" {
                location = anchor
                restored = event["restored"] as? Bool
            } else {
                selection = anchor
            }
        }
    }

    @MainActor
    private static func checkWebNarration(in root: URL) async throws {
        enum FixtureError: Error { case delayedChapter }
        let first = "<html><body><p>Hidden prefix. <em id='anchor'>Chosen Café 🧾</em> plus remainder.</p></body></html>"
        let second = "<html lang='en'><body><p>Next chapter.</p><p style='display:none'>Hidden second text</p><p>Last paragraph.</p></body></html>"
        let file = try makeEPUB(in: root, name: "Web narration", chapterMarkup: first, notesMarkup: second, notesLinear: true)
        let browser = try await openPublicationFixture(file)
        let selector = try await browser.callAsyncJavaScript("""
            const reader = document.querySelector('foliate-view');
            const doc = reader.renderer.getContents().find(item => item.index === 0)?.doc;
            const node = doc?.getElementById('anchor')?.firstChild;
            if (!node) return null;
            const range = doc.createRange();
            range.selectNodeContents(node);
            return reader.getCFI(0, range);
            """, in: nil, contentWorld: .page) as? String
        guard let selector else { preconditionFailure("WebKit did not mount the narration fixture") }
        let initialLocation = try await browser.evaluateJavaScript("document.querySelector('foliate-view').lastLocation.cfi") as? String
        var loads: [Int?] = []
        var failOnce = true
        func source(selectionOnly: Bool) -> ReaderWebSpeech {
            ReaderWebSpeech { index in
                loads.append(index)
                if index == 1 && failOnce { failOnce = false; throw FixtureError.delayedChapter }
                let result = try await browser.callAsyncJavaScript("return await window.reader.speechChapter(anchor, selectionOnly, index, 'fixture')",
                    arguments: ["anchor": selector, "selectionOnly": selectionOnly, "index": index as Any? ?? NSNull()],
                    in: nil, contentWorld: .page)
                guard let result, JSONSerialization.isValidJSONObject(result) else { return nil }
                return try JSONDecoder().decode(ReaderWebSpeech.Chapter.self, from: JSONSerialization.data(withJSONObject: result))
            }
        }

        let selected = source(selectionOnly: true).stream()
        let selectedPassage = try await selected.load(selected.position)!
        let selectedEnd = try await selected.load(selectedPassage.end)
        precondition(selectedPassage.text == "Chosen Café 🧾" && selectedEnd == nil && loads == [nil])
        loads.removeAll()

        let ongoing = source(selectionOnly: false).stream()
        let opening = try await ongoing.load(ongoing.position)!
        precondition(opening.start.section == 0 && opening.text == "Chosen Café 🧾 plus remainder.")
        do {
            _ = try await ongoing.load(opening.end)
            preconditionFailure("The first attempt to load the next chapter had to fail")
        } catch FixtureError.delayedChapter {}
        let continuation = try await ongoing.load(opening.end)!
        let last = try await ongoing.load(continuation.end)!
        let end = try await ongoing.load(last.end)
        precondition(continuation.start.section == 1 && continuation.text == "Next chapter." && continuation.language == "en")
        precondition(last.text == "Last paragraph." && end == nil && loads == [nil, 1, 1])
        let finalLocation = try await browser.evaluateJavaScript("document.querySelector('foliate-view').lastLocation.cfi") as? String
        precondition(initialLocation != nil && initialLocation == finalLocation)

        let fixedFile = try makeEPUB(in: root, name: "Fixed Web narration", chapterMarkup: """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><meta name="viewport" content="width=720,height=900"/></head>
            <body><p>First line of the fixed page.</p></body></html>
            """, fixedLayout: true)
        let fixed = try await openPublicationFixture(fixedFile)
        let fixedPage = try await fixed.callAsyncJavaScript("""
            const reader = document.querySelector('foliate-view');
            return await window.reader.speechChapter(reader.lastLocation.cfi, false, null, 'fixture');
            """, in: nil, contentWorld: .page)
        guard let fixedPage, JSONSerialization.isValidJSONObject(fixedPage) else {
            preconditionFailure("WebKit did not return the fixed page narration")
        }
        let fixedChapter = try JSONDecoder().decode(ReaderWebSpeech.Chapter.self, from: JSONSerialization.data(withJSONObject: fixedPage))
        precondition(fixedChapter.index == 0 && fixedChapter.passages.map(\.text) == ["First line of the fixed page."])
        print("WebKit narration read a fixed page, clipped selection, retried and crossed a chapter without moving the visible page")
    }

    @MainActor
    private static func checkWebExcerptCitation(in root: URL, fixedLayout: Bool) async throws {
        let paragraph = "<p id='quote'>Opening. Same <em>Café 🧾</em> across spans. Closing.</p>"
        let layout = fixedLayout ? "Fixed" : "Reflowable"
        let viewport = fixedLayout ? "<meta name='viewport' content='width=600,height=800' />" : ""
        let markup = "<html xmlns='http://www.w3.org/1999/xhtml'><head><title>Chapter</title>\(viewport)</head><body>\(paragraph)</body></html>"
        let file = try makeEPUB(in: root, name: "Web Excerpts \(layout)", chapterMarkup: markup, notesMarkup: markup,
                                notesLinear: true, fixedLayout: fixedLayout)
        let library = ReaderLibrary(root: root.appending(path: "Web Excerpt Library \(layout)"))
        let book = try await library.importBook(from: file)
        let capture = OpenCapture()
        let browser = try await openPublicationFixture(file, revision: book.id, handler: capture)
        let selected = try await browser.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            await window.reader.navigate('location', 'notes.xhtml');
            const doc = view.renderer.getContents().find(page => page.index === 1)?.doc;
            const element = doc?.getElementById('quote');
            if (!element) return false;
            const range = doc.createRange();
            range.setStart(element.firstChild, 'Opening. '.length);
            range.setEnd(element.lastChild, ' across spans.'.length);
            const selection = doc.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            doc.dispatchEvent(new Event('selectionchange'));
            return true;
            """, in: nil, contentWorld: .page)
        for _ in 0..<25 where capture.selection == nil { try await Task.sleep(for: .milliseconds(20)) }
        guard selected as? Bool == true, let anchor = capture.selection, anchor.resource == "notes.xhtml" else {
            throw ReaderFailure.storage("WebKit did not capture the selected quote from the second chapter.")
        }
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor))
        let quote = "Same Café 🧾 across spans."
        let read = try await browser.callAsyncJavaScript("return await window.reader.citationText(anchor)",
                                                        arguments: ["anchor": encoded], in: nil, contentWorld: .page)
        guard let cited = read as? [String: Any], cited["text"] as? String == quote, cited["index"] as? Int == 1 else {
            throw ReaderFailure.storage("WebKit did not resolve the exact selection across inline elements.")
        }
        let target = ReaderAICitationTarget(label: "Section 2", anchor: .web(anchor), text: quote)
        let excerpt = ReaderNoteExcerptDraft(book: book, revision: nil, target: target, quote: quote, annotationID: "web-mark")
        let note = try await library.saveExcerpt(excerpt, comment: "", to: nil, title: "Web Excerpt", operation: UUID())
        guard let saved = note.excerpts?.first?.draft, saved == excerpt else {
            throw ReaderFailure.storage("The note did not retain the renderer-specific excerpt anchor.")
        }
        let edition = try await library.citedBookEdition(for: saved.citation)
        precondition(edition.file.fingerprint == book.id)

        // Resolve the exact pre-upgrade anchor with the native chapter and native selection geometry.
        let publication = try ReaderEPUBPackage(file: file)
        let first = try publication.chapter(at: 0)
        let second = try publication.chapter(at: 1)
        let spineID = publication.spine[1].resource.id
        let persisted = saved.citation.target
        guard let nativeRange = persisted.reflowRange(in: second, revision: book.id, spineID: spineID) else {
            throw ReaderFailure.storage("The native reader did not resolve the old \(layout.lowercased()) CFI.")
        }
        precondition((second.text.string as NSString).substring(with: NSRange(nativeRange)) == quote)
        precondition(persisted.reflowRange(in: first, revision: book.id,
                                          spineID: publication.spine[0].resource.id) == nil)
        precondition(persisted.reflowRange(in: second, revision: String(repeating: "f", count: 64),
                                          spineID: spineID) == nil)
        precondition(persisted.reflowRange(in: second, revision: book.id, spineID: "wrong") == nil)

        var damaged = anchor
        damaged.selector = "epubcfi(/999/999)"
        let broken = ReaderAICitationTarget(label: "Broken", anchor: .web(damaged), text: quote)
        precondition(broken.reflowRange(in: second, revision: book.id, spineID: spineID) == nil)
        damaged = anchor
        damaged.prefix = "Unrelated preceding words."
        let unrelated = ReaderAICitationTarget(label: "Wrong context", anchor: .web(damaged), text: quote)
        precondition(unrelated.reflowRange(in: second, revision: book.id, spineID: spineID) == nil)
        let mismatched = ReaderAICitationTarget(label: "Wrong digest", anchor: .web(anchor), text: "Changed quote.")
        precondition(mismatched.reflowRange(in: second, revision: book.id, spineID: spineID) == nil)
        let placed = try ReaderEPUBLayout(package: publication, chapter: second,
                                         configuration: .init(viewport: .init(width: 600, height: 800), appearance: .init()))
        let page = placed.pageIndex(forLogicalOffset: nativeRange.lowerBound)!
        precondition(!placed.selectionRects(for: nativeRange, onPage: page).isEmpty)

        let reopened = try await openPublicationFixture(file, revision: book.id)
        let replay = try await reopened.callAsyncJavaScript("""
            const view = document.querySelector('foliate-view');
            const pageAt = index => view.renderer.getContents().find(page => page.index === index);
            if (!pageAt(0)?.doc) return 'fixture did not open the first chapter';
            if (await window.reader.goToCitation(anchor, 'changed quote')) return 'changed quote accepted';
            const wrongChapter = { ...anchor, resource: 'chapter.xhtml' };
            if (await window.reader.citationText(wrongChapter)) return 'chapter mismatch accepted';
            const broken = { ...anchor, selector: 'epubcfi(/999/999)' };
            if (await window.reader.citationText(broken)) return 'fell back to matching text';
            if (!await window.reader.goToCitation(anchor, text)) return 'citation did not open';
            const layer = pageAt(1)?.overlayer?.element;
            if (!layer?.querySelector('rect')) return 'second chapter was not highlighted';
            if (!await window.reader.goToCitation(anchor, text) || layer.childElementCount !== 1) return 'replay duplicated highlight';
            return 'ok';
            """, arguments: ["anchor": encoded, "text": quote], in: nil, contentWorld: .page)
        guard replay as? String == "ok" else {
            throw ReaderFailure.storage("Web citation replay failed: \(String(describing: replay))")
        }
        let wrongEdition = try await openPublicationFixture(file, revision: String(repeating: "f", count: 64))
        let mismatch = try await wrongEdition.callAsyncJavaScript("return await window.reader.goToCitation(anchor, text)",
            arguments: ["anchor": encoded, "text": quote], in: nil, contentWorld: .page)
        precondition(mismatch as? Bool == false)
        print("Legacy excerpts verified the native \(layout.lowercased()) CFI range and highlighted the second chapter without retargeting repeated text")
    }

    @MainActor
    private static func checkVerticalPublicationLayout(in root: URL) async throws {
        for (mode, inlineDirection, progression) in [("vertical-lr", "ltr", "ltr"), ("vertical-rl", "rtl", "rtl")] {
            let text = String(repeating: "中文竖排与章节锚点测试。", count: 6)
            let paragraphs = (0..<140).map { "<p id=\"p\($0)\">\($0)。\(text)</p>" }.joined()
            let chapter = """
                <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title><style>
                html, body { writing-mode: \(mode); direction: \(inlineDirection); font-size: 18px; }
                </style></head><body>\(paragraphs)</body></html>
                """
            let file = try makeEPUB(in: root, name: mode, chapterMarkup: chapter)
            let browser = try await openPublicationFixture(file)
            let result = try await browser.callAsyncJavaScript("""
                const renderer = document.querySelector('foliate-view')?.renderer;
                const doc = renderer?.getContents()[0]?.doc;
                const target = doc?.getElementById('p68');
                if (!target || renderer.pageDirection !== progression) return 'wrong reading direction';
                const visible = () => {
                    const range = doc.createRange();
                    range.selectNodeContents(target);
                    const rect = range.getClientRects()[0];
                    const frame = doc.defaultView.frameElement.getBoundingClientRect();
                    const viewport = renderer.getBoundingClientRect();
                    const x = frame.left + (rect.left + rect.right) / 2;
                    const y = frame.top + (rect.top + rect.bottom) / 2;
                    return x >= viewport.left && x <= viewport.right && y >= viewport.top && y <= viewport.bottom;
                };
                const initial = renderer.start;
                await window.reader.turnWithArrow(progression === 'ltr');
                if (renderer.start <= initial) return 'did not advance in paginated mode';
                await window.reader.turnWithArrow(progression === 'rtl');
                if (renderer.start !== initial) return 'did not return in paginated mode';
                await renderer.goTo({index: 0, anchor: () => target});
                if (!visible()) return 'paginated anchor is offscreen';
                await window.reader.style({flow: 'scrolled'});
                if (renderer.getAttribute('dir') !== progression || !visible()) return 'continuous layout lost the anchor';
                await renderer.goTo({index: 0, anchor: 0});
                const beginning = renderer.start;
                await renderer.prev();
                await renderer.next();
                if (renderer.start <= beginning) return 'turning backward at the start blocked navigation';
                await renderer.goTo({index: 0, anchor: 1});
                const end = renderer.start;
                await renderer.next();
                await renderer.prev();
                return renderer.start < end ? 'ok' : 'turning forward at the end blocked navigation';
                """, arguments: ["progression": progression], in: nil, contentWorld: .page)
            precondition(result as? String == "ok", "\(mode) layout: \(String(describing: result))")
        }
        print("Vertical EPUB pagination, continuous anchors and boundary navigation passed")
    }

    @MainActor
    private static func checkDerivedEPUB(in root: URL, library: ReaderLibrary, kindle: ReaderBook,
                                         epub: URL, invalid: URL) async throws {
        let original = try await library.file(for: kindle)
        let originalHash = try SHA256.hash(data: Data(contentsOf: original)).map { String(format: "%02x", $0) }.joined()
        let edition = try await library.importDerivedEPUB(from: epub, converter: "Fixture converter 1.0", for: kindle)
        let snapshot = try await library.snapshot()
        guard let selected = snapshot.books.first(where: { $0.id == kindle.id }) else { preconditionFailure() }
        precondition(selected.epubRevisionID == edition.id && selected.format == .azw3 && selected.title == kindle.title)
        let managed = try await library.file(for: edition)
        let bytes = try Data(contentsOf: managed)
        let originalBytes = try Data(contentsOf: epub)
        precondition(bytes == originalBytes && originalHash == kindle.id)
        let duplicate = try await library.importDerivedEPUB(from: epub, converter: edition.converter, for: selected)
        precondition(duplicate == edition)
        do {
            _ = try await library.importDerivedEPUB(from: invalid, converter: "Invalid conversion", for: selected)
            preconditionFailure("A derived edition missing a required chapter was accepted")
        } catch ReaderFailure.invalidFormat {}
        let revisions = try await library.derivedEPUBs(for: kindle.generation)
        precondition(revisions == [edition])

        let browser = try await openPublicationFixture(managed, revision: edition.file.fingerprint)
        let position = ReaderLocation(selector: "epubcfi(/6/2!/4/2)", resource: "old-kf8-resource", spineID: "old-spine",
                                      chapterPath: #"["Chapter"]"#, publicationRevision: kindle.id, quote: "Sample text")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(position))
        let moved = try await browser.callAsyncJavaScript("return await window.reader.goToAnchor(position, false)",
                                                          arguments: ["position": json], in: nil, contentWorld: .page)
        let destination = moved as? [String: Any]
        precondition(destination?["publicationRevision"] as? String == edition.file.fingerprint &&
                     destination?["resource"] as? String == "chapter.xhtml", "Mapped chapter did not restore the old quote")
        let stale = try await library.savePosition(position, for: kindle.id, reachedEnd: false)
        precondition(stale == nil)
        let onScreen = try await library.savePosition(position, for: kindle.id, reachedEnd: false,
                                                       readingEditionID: kindle.id)
        precondition(onScreen?.location == position)
        let wrongEdition = try await library.savePosition(position, for: kindle.id, reachedEnd: false,
                                                           readingEditionID: edition.id)
        precondition(wrongEdition == nil)
        let savedState = try await library.readingState(for: kindle.id)
        precondition(savedState?.book.epubRevisionID == edition.id && savedState?.book.primaryPosition == onScreen)
        let bookmark = ReaderBookmark(bookID: kindle.id, location: position, title: "Original quote")
        try await library.addBookmark(bookmark)
        let peer = ReaderLibrary(root: root.appending(path: "Cloud edition receiver"))
        let changes = try await library.pendingCloudChanges()
        let editionChange = changes.first { $0.kind == .epubRevision && $0.id == edition.id }!
        let bookChange = changes.first { $0.kind == .book && $0.id == kindle.id }!
        _ = try await peer.applyCloudCatalogPage([.init(change: bookChange, systemFields: Data([1]))],
                                                  account: "edition", checkpoint: Data([1]))
        let missingEdition = try await peer.derivedEPUB(edition.id, for: kindle.generation)
        precondition(missingEdition == nil)
        _ = try await peer.applyCloudCatalogPage([.init(change: editionChange, systemFields: Data([2]))],
                                                  account: "edition", checkpoint: Data([2]))
        do {
            _ = try await peer.installCloudEdition(original, for: edition)
            preconditionFailure("Mismatched derived file accepted")
        } catch ReaderFailure.invalidEdition {}
        let editionOnly = try await peer.installCloudEdition(epub, for: edition)
        let partial = try await peer.snapshot()
        precondition(partial.booksWithRemovableFiles == [kindle.id] && partial.localBooks.isEmpty)
        try await peer.removeDownloadedFile(selected)
        precondition(!FileManager.default.fileExists(atPath: editionOnly.path))

        try await peer.prepareOfflineReading(kindle.generation) { request in
            switch request {
            case .original(let selected): _ = try await peer.installCloudFile(original, for: selected)
            case .epub(let requested):
                precondition(requested == edition)
                _ = try await peer.installCloudEdition(epub, for: requested)
            case .pdf: preconditionFailure("An AZW3 requested a PDF revision")
            }
        }
        let peerFile = try await peer.file(for: edition)
        let peerBytes = try Data(contentsOf: peerFile)
        let peerSnapshot = try await peer.snapshot()
        precondition(peerBytes == bytes && peerSnapshot.localBooks.contains(kindle.id))
        try await peer.removeDownloadedFile(selected)
        precondition(!FileManager.default.fileExists(atPath: peerFile.path))
        let archived = try await library.freezeBackup()
        precondition(archived.catalog.editions == [edition] && archived.localFiles.contains(edition.file.fingerprint))
        let backup = try await ReaderBackupArchive.create(from: archived)
        let published = root.appending(path: "Edition.synomancerlibrary")
        try ReaderBackupArchive.publish(backup, to: published)
        let restored = ReaderLibrary(root: root.appending(path: "Restored edition"))
        let preview = try await restored.previewRestore(ReaderBackupArchive.read(published))
        try await restored.restoreBackup(preview, replaceConflicts: false)
        let restoredURL = try await restored.file(for: edition)
        let restoredBytes = try Data(contentsOf: restoredURL)
        let restoredSnapshot = try await restored.snapshot()
        precondition(restoredBytes == bytes && restoredSnapshot.bookmarks.contains { $0.id == bookmark.id })
        try await restored.selectEdition(nil, for: selected)
        let switched = try await restored.snapshot().books.first { $0.id == kindle.id }
        precondition(switched?.epubRevisionID == nil && switched?.preferredEditionID == kindle.id)
        let native = try ReaderEPUBPackage(file: restoredURL)
        let chapter = try native.chapter(at: 0)
        let cited = ReaderAICurrentText.reflow(in: chapter, within: 0..<chapter.text.length, at: 0,
                                              revision: edition.file.fingerprint, spineID: native.spine[0].resource.id,
                                              sectionCount: native.spine.count, label: "Converted chapter")!.passage
        let reference = ReaderAINoteReference(id: UUID(), number: 1, answerBytes: 0..<6,
                                             source: .book(kindle.generation, revision: edition.id.lowercased()), target: cited.citation!)
        let historical = try await restored.citedBookEdition(for: reference)
        precondition(historical.content == .epub(edition) && !historical.isCurrent)
        try await ReaderLibrary.verifyCitedBookFile(restoredURL, identity: historical.file)
        precondition(reference.target.reflowRange(in: chapter, revision: historical.file.fingerprint,
                                                 requiringExactAnchor: true) != nil)
        try await restored.setRemoved(true, for: kindle.id)
        try await restored.closeDeletedBook(kindle.generation)
        try await restored.drainClosedFileCleanup()
        precondition(!FileManager.default.fileExists(atPath: restoredURL.path))
        let newGeneration = try await restored.previewRestore(ReaderBackupArchive.read(published))
        try await restored.restoreBackup(newGeneration, replaceConflicts: false)
        let reopened = try await restored.citedBookEdition(for: reference)
        guard case .epub(let newEdition) = reopened.content else { preconditionFailure("The restored EPUB edition was lost") }
        precondition(newEdition.id != edition.id && newEdition.file == edition.file && reopened.isCurrent)
        precondition(reopened.source == .book(newEdition.generation, revision: newEdition.id.lowercased()))
        let reopenedFile = try await restored.file(for: newEdition)
        try await ReaderLibrary.verifyCitedBookFile(reopenedFile, identity: historical.file)
        let reopenedPackage = try ReaderEPUBPackage(file: reopenedFile)
        let reopenedChapter = try reopenedPackage.chapter(at: 0)
        precondition(reference.target.reflowRange(in: reopenedChapter, revision: newEdition.file.fingerprint,
                                                 requiringExactAnchor: true) != nil)
        print("AZW3 derived EPUB validation, edition-bound navigation, backup and deletion passed")
    }

    private static func checkEbookPositionBarTargets() {
        let linear = [1, 2, 4, 5]
        func target(_ value: Double) -> ReaderEbookPosition.SourcePosition? {
            ReaderEbookPosition.sourcePosition(at: value, sectionCount: 7, linear: linear)
        }
        precondition(target(0) == .init(section: 1, fractionInSection: 0))
        precondition(target(0.5) == .init(section: 4, fractionInSection: 0))
        precondition(target(0.75) == .init(section: 5, fractionInSection: 0.25))
        precondition(target(1) == .init(section: 5, fractionInSection: 1))
        precondition(target(.nan) == nil)
        let insideGrapheme = ReaderEbookPosition.SourcePosition(section: 1, fractionInSection: 0.5)
        precondition(insideGrapheme.textOffset(in: "A😀B") == 1)
        precondition(insideGrapheme.textOffset(in: "Ae\u{0301}B") == 1)
        precondition(target(1)?.textOffset(in: "A😀B") == 4)
        precondition(ReaderEbookPosition.fixedPage(at: 0.5, count: 8) == 4)
        precondition(ReaderEbookPosition.fixedPage(at: 1, count: 8) == 7)
        precondition(ReaderEbookPosition.fixedPosition(6...7, count: 8).fraction == 1)
        let starts: [Double?] = [0, 0, 0.15, 0.5, 0.5, 1, 1]
        precondition(ReaderEbookPosition.webSection(at: 0, starts: starts) == 1)
        precondition(ReaderEbookPosition.webSection(at: 0.149, starts: starts) == 1)
        precondition(ReaderEbookPosition.webSection(at: 0.15, starts: starts) == 2)
        precondition(ReaderEbookPosition.webSection(at: 0.5, starts: starts) == 4)
        precondition(ReaderEbookPosition.webSection(at: 1, starts: starts) == 4)
        let pageSlots = ReaderEbookPosition.ChapterPages(length: 25, pageEnds: [17, 25],
            pageLeaves: [0..<2, 2..<3], secondLeafStarts: [9, nil], tables: [], titles: [])
        precondition(pageSlots.leafCount == 3 && pageSlots.leafIndex(at: 8) == 0)
        precondition(pageSlots.leafIndex(at: 9) == 1 && pageSlots.leafIndex(at: 24) == 2)
        precondition(ReaderEbookPosition.remainingPages(after: 4, count: 12, starts: []) == nil)
        precondition(ReaderEbookPosition.remainingPages(after: 4, count: 12, starts: [3, 5, 8]) == 0)
        precondition(ReaderEbookPosition.remainingPages(after: 5, count: 12, starts: [3, 5, 8]) == 2)
        precondition(ReaderEbookPosition.remainingPages(after: 8, count: 12, starts: [3, 5, 8]) == 4)
        print("Ebook progress mapped linear source ranges, Unicode boundaries, physical pages and web section fractions")
    }

    private static func checkEbookHistoryRequests() {
        var history = ReaderEbookHistory<Int>()
        history.recordJump(from: 10)
        history.recordJump(from: 20)
        history.enqueue(.back)
        history.enqueue(.back)
        precondition(history.destination == 20 && !history.canMove(.back) && history.canMove(.forward))
        history.enqueue(.forward)

        // Resolve each destination only after the previous page has been installed.
        history.finishRequest(from: 30)
        precondition(history.destination == 10)
        history.finishRequest(from: 20)
        precondition(history.destination == 20)
        history.finishRequest(from: 10)
        precondition(history.nextRequest == nil && history.back == [10] && history.forward == [30])

        var missingChapter = ReaderEbookHistory<Int>()
        missingChapter.recordJump(from: 10)
        missingChapter.enqueue(.back)
        missingChapter.enqueue(.forward)
        missingChapter.finishRequest(from: nil)
        precondition(missingChapter.destination == nil && missingChapter.back == [10] && missingChapter.forward.isEmpty)
        missingChapter.finishRequest(from: nil)
        precondition(missingChapter.canMove(.back) && !missingChapter.canMove(.forward))

        history.enqueue(.back)
        history.cancelRequests()
        precondition(history.nextRequest == nil && history.back == [10] && history.forward == [30])
        history.recordJump(from: 20)
        precondition(history.back == [10, 20] && history.forward.isEmpty)
        print("Ebook history kept the order of queued requests and preserved both stacks after failed or interrupted loads")
    }

    private static func checkContinuousChapterFrames(in root: URL) throws {
        let spine = ReaderEPUBContinuousSpine(linear: [0, 1, 3, 4, 5, 7])
        precondition(spine.window(around: 0) == [0, 1, 3])
        precondition(spine.window(around: 7) == [4, 5, 7])
        let window = spine.window(around: 3)
        precondition(window == [0, 1, 3, 4, 5])
        precondition(spine.contiguous(in: window, around: 3, available: [0, 3, 5]) == [3])
        precondition(spine.contiguous(in: window, around: 3, available: [0, 1, 3, 4, 5]) == window)
        precondition(spine.window(around: 2) == [0, 1, 2, 3, 4])
        precondition(spine.window(around: 3, visible: [1, 3, 4, 5]) == [0, 1, 3, 4, 5, 7])
        let scrollingBack = spine.window(around: 4, visible: [4, 5])
        precondition(spine.contiguous(in: scrollingBack, around: 4, available: [1, 4, 5, 7],
                                      retaining: [4, 5, 7]) == [4, 5, 7])
        precondition(spine.contiguous(in: scrollingBack, around: 4, available: [1, 3, 4, 5, 7],
                                      retaining: [4, 5, 7]) == [1, 3, 4, 5, 7])
        let shortChapterViewport = spine.window(around: 0, visible: [0, 1, 3])
        precondition(shortChapterViewport == [0, 1, 3, 4, 5])
        precondition(spine.contiguous(in: shortChapterViewport, around: 0, available: [0, 1, 3, 5]) == [0, 1, 3])

        let viewport = CGSize(width: 500, height: 620)
        for (rule, mode) in [("", ReaderEPUBWritingMode.horizontal), ("writing-mode: vertical-rl", .verticalRightToLeft),
                             ("writing-mode: vertical-lr", .verticalLeftToRight)] {
            let file = try makeEPUB(in: root, name: "Continuous Tails \(mode)",
                                    chapterMarkup: "<html><body style='\(rule)'><p>始於初章。</p><p>相接於下一章。</p></body></html>")
            let package = try ReaderEPUBPackage(file: file)
            let chapter = try package.chapter(at: 0)
            let layout = try ReaderEPUBLayout(package: package, chapter: chapter,
                                              configuration: .init(viewport: viewport, appearance: .init(flow: .scrolled)))
            precondition(layout.writingMode == mode && layout.pages.count == 1)
            let progressPages = layout.progressPages()
            precondition(progressPages.count == layout.pages.count)
            for offset in 0...chapter.text.length {
                precondition(progressPages.pageIndex(at: offset) == layout.pageIndex(forLogicalOffset: offset))
            }
            let compact = layout.continuousFrame(onPage: 0, mode: mode)
            switch mode {
            case .horizontal: precondition(compact.height < viewport.height && compact.width == viewport.width)
            case .verticalRightToLeft: precondition(compact.minX > 0 && compact.maxX == viewport.width)
            case .verticalLeftToRight: precondition(compact.minX == 0 && compact.width < viewport.width)
            }
            precondition(layout.firstVisibleOffset(onPage: 0, in: compact) == 0)
            let saved = (chapter.text.string as NSString).range(of: "相接於下一章。").location
            precondition(saved != NSNotFound)
            guard let offset = layout.continuousLeadingOffset(forLogicalOffset: saved, onPage: 0, mode: mode) else {
                preconditionFailure("A saved line in the middle of the page had no continuous scroll offset")
            }
            precondition(offset > 0)
            precondition(layout.continuousLeadingOffset(forLogicalOffset: 0, onPage: 0, mode: mode) == nil)
            var view = compact
            switch mode {
            case .horizontal:
                view.origin.y += offset
                view.size.height -= offset
            case .verticalLeftToRight:
                view.origin.x += offset
                view.size.width -= offset
            case .verticalRightToLeft:
                view.size.width -= offset
            }
            precondition(layout.continuousAnchorOffset(onPage: 0, in: view) == saved)
            let nextCharacter = saved + 1
            let box = layout.selectionRects(for: nextCharacter..<(nextCharacter + 1), onPage: 0).first!
            let exposed = box.insetBy(dx: box.width * 0.22, dy: box.height * 0.22)
            precondition(layout.firstVisibleTextOffset(onPage: 0, in: exposed, tableOffset: nil) == nextCharacter,
                         "The first visible narration character must follow source order in \(mode)")
            let trailingMargin: CGRect
            switch mode {
            case .horizontal: trailingMargin = CGRect(x: 0, y: compact.maxY - 2, width: compact.width, height: 2)
            case .verticalLeftToRight:
                trailingMargin = CGRect(x: compact.maxX - 2, y: 0, width: 2, height: compact.height)
            case .verticalRightToLeft:
                trailingMargin = CGRect(x: compact.minX, y: 0, width: 2, height: compact.height)
            }
            precondition(layout.continuousAnchorOffset(onPage: 0, in: trailingMargin) == nil)
        }
        print("Continuous EPUB kept ordered neighboring chapters, trimmed page ends and restored the saved line in all writing modes")
    }

    @MainActor
    private static func checkFootnoteHistory(in root: URL) async throws {
        let paragraph = "<p>\(String(repeating: "A paragraph set before the reference. ", count: 12))</p>"
        let preceding = String(repeating: paragraph, count: 25)
        let chapter = """
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <head><title>Main text</title></head><body>\(preceding)
            <p id="reference">The original paragraph <a epub:type="noteref" href="notes.xhtml#%E8%84%9A%E6%B3%A8%E4%B8%80">Note one</a>.</p>
            \(preceding)</body></html>
            """
        let notes = """
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <head><title>Notes</title></head><body>\(preceding)
            <aside id="脚注一" epub:type="footnote"><p>The exact footnote target.</p></aside>
            \(preceding)</body></html>
            """
        let file = try makeEPUB(in: root, name: "Footnote History", chapterMarkup: chapter, notesMarkup: notes)
        try await checkFootnoteNavigation(file)
        if let converter = ProcessInfo.processInfo.environment["SYNOMANCER_READER_EBOOK_CONVERT"] {
            // Calibre converts an escaped non-ASCII fragment in this fixture to chapter start.
            let source = try makeEPUB(in: root, name: "Kindle Footnote History",
                                      chapterMarkup: chapter.replacingOccurrences(of: "%E8%84%9A%E6%B3%A8%E4%B8%80", with: "note-one"),
                                      notesMarkup: notes.replacingOccurrences(of: "脚注一", with: "note-one"))
            let kindle = try kindleFixture(source, converter: converter)
            try await checkNativeKF8Footnote(kindle)
            try await checkFootnoteNavigation(kindle)
        }
    }

    private static func checkKF8TextSource() throws {
        let bytes = Data("""
        <html xmlns="http://www.w3.org/1999/xhtml"><head/><body><p>甲🙂乙&amp;丙<!--gap--><![CDATA[丁]]><em>戊</em>己</p></body></html>
        """.utf8)
        let root = try ReaderEPUBMarkup.readChapter(bytes, mediaType: "application/xhtml+xml")
        let lexical = try ReaderKF8TextSource.read(bodyIn: root, bytes: bytes, encoding: .utf8)
        let path = [4, 2, 1]
        let thirdCharacter = bytes.range(of: Data("乙".utf8))!.lowerBound
        let ampersand = bytes.range(of: Data("&amp;".utf8))!
        let cdata = bytes.range(of: Data("丁".utf8))!.lowerBound
        let comment = bytes.range(of: Data("<!--gap-->".utf8))!.lowerBound
        precondition(lexical?.byte(at: .init(path: path, offset: 3), affinity: .after) == thirdCharacter)
        precondition(lexical?.byte(at: .init(path: path, offset: 2), affinity: .after) == nil)
        precondition(lexical?.point(at: thirdCharacter + 1, affinity: .after) == nil)
        precondition(lexical?.byte(at: .init(path: path, offset: 4), affinity: .after) == ampersand.lowerBound)
        precondition(lexical?.point(at: ampersand.upperBound, affinity: .before)?.offset == 5)
        precondition(lexical?.point(at: ampersand.lowerBound + 1, affinity: .after) == nil)
        precondition(lexical?.byte(at: .init(path: path, offset: 6), affinity: .after) == cdata)
        precondition(lexical?.byte(at: .init(path: path, offset: 6), affinity: .before) == comment)

        let authored = "<html><head></head><body><p>café&copy; &#128512;</p></body></html>"
        let cp1252 = authored.data(using: .windowsCP1252)!
        let html = try ReaderEPUBMarkup.readChapter(Data(authored.utf8), mediaType: "text/html")
        let windows = try ReaderKF8TextSource.read(bodyIn: html, bytes: cp1252, encoding: .windows1252)
        precondition(windows?.byte(at: .init(path: path, offset: 3), affinity: .after) == cp1252.firstIndex(of: 233))
        let numericEntity = cp1252.range(of: Data("&#128512;".utf8))!
        precondition(windows?.point(at: numericEntity.upperBound, affinity: .before)?.offset == 8)
        var different = bytes
        different[ampersand.lowerBound] = 65
        let mismatch = try ReaderKF8TextSource.read(bodyIn: root, bytes: different, encoding: .utf8)
        precondition(mismatch == nil)
        print("KF8 UTF-16 byte mapping passed for astral characters, entities, markup gaps, CDATA and Windows-1252")
    }

    @MainActor
    private static func checkNativeKF8Footnote(_ url: URL) async throws {
        let file = try ReaderKindleFile(file: url)
        let book = try ReaderKF8Publication(file: file)
        let publication = try ReaderKF8ReflowPublication(file: url)
        for index in book.sections.indices {
            let document = try book.chapter(at: index).markup()
            guard let href = document.firstDescendant(where: { $0.name == "a" && $0.label == "Note one" })?.attributes["href"] else {
                continue
            }
            guard let target = book.location(for: href), target.section != index, let source = book.source(at: target) else {
                preconditionFailure("Native KF8 footnote did not resolve to a source fragment")
            }
            precondition(source.fragmentID != nil && source.fragmentByte != nil && book.location(for: href + "#bad") == nil)
            let chapter = try book.chapter(at: target.section)
            let fragmentStart = chapter.bytes[target.byte..<min(target.byte + 1200, chapter.bytes.count)]
            precondition(chapter.encoding.decode(Data(fragmentStart)).contains("The exact footnote target."))
            var original: UInt8?
            try file.readTextRecords { range, bytes in
                if range.contains(source.originalByte) { original = bytes[source.originalByte - range.lowerBound] }
            }
            precondition(original == chapter.bytes[target.byte])
            let origin = try publication.chapter(at: index)
            guard let reference = origin.elements.first(where: { element in
                element.link != nil && (origin.text.string as NSString).substring(with: NSRange(element.range))
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "Note one"
            }), case let .book(destination)? = reference.link else {
                preconditionFailure("The Core Text chapter lost the Kindle footnote link")
            }
            let note = try publication.chapter(at: target.section)
            guard let offset = note.offset(for: destination),
                  let range = note.elements.first(where: { $0.id == "note-one" })?.range else {
                preconditionFailure("The Core Text chapter could not locate the Kindle footnote")
            }
            precondition(range.contains(offset))
            let location = ReaderEPUBAnchor.location(in: note, range: offset..<offset, revision: "kindle",
                                                     spineID: publication.spine[target.section].resource.id,
                                                     sectionCount: publication.spine.count)!
            let restored = ReaderEPUBAnchor.resolve(location, in: note, revision: "kindle")
            precondition(location.spineID?.hasPrefix("kf8:1:0:") == true && restored == offset..<offset)
            let expectedText = chapter.bytes.range(of: Data("The exact footnote target.".utf8))!
            let expectedStart = book.source(at: .init(section: target.section, byte: expectedText.lowerBound))
            precondition(expectedStart?.fragmentID != nil && location.kf8Source?.start == expectedStart && location.kf8Source?.end == nil)
            let longRange = (range.lowerBound - 10_000)..<(range.upperBound + 6_000)
            let annotation = ReaderEPUBAnchor.location(in: note, range: longRange, revision: "kindle",
                                                       spineID: location.spineID!, sectionCount: publication.spine.count)!
            precondition(annotation.kf8Source?.start.fragmentID != nil && annotation.kf8Source?.end?.fragmentID != nil)
            precondition(annotation.kf8Source?.start.fragmentID != annotation.kf8Source?.end?.fragmentID)
            var restoredAnnotation = try JSONDecoder().decode(ReaderLocation.self, from: JSONEncoder().encode(annotation))
            precondition(restoredAnnotation == annotation)
            restoredAnnotation.selector = nil
            precondition(ReaderEPUBAnchor.resolve(restoredAnnotation, in: note, revision: "kindle") == longRange)
            var unsupported = location
            unsupported.kf8Source?.version = 2
            unsupported.selector = nil
            precondition(ReaderEPUBAnchor.resolve(unsupported, in: note, revision: "kindle") == offset..<offset)
            let repeated = (note.text.string as NSString).range(of: "A paragraph set before the reference.")
            let repeatedRange = repeated.location..<NSMaxRange(repeated)
            var ambiguous = ReaderEPUBAnchor.location(in: note, range: repeatedRange, revision: "kindle",
                                                      spineID: location.spineID!, sectionCount: publication.spine.count)!
            ambiguous.prefix = nil
            ambiguous.suffix = nil
            precondition(ambiguous.kf8Source != nil && ReaderEPUBAnchor.resolve(ambiguous, in: note, revision: "kindle") == repeatedRange)
            ambiguous.kf8Source?.version = 2
            precondition(ReaderEPUBAnchor.resolve(ambiguous, in: note, revision: "kindle") == nil)
            try await checkKF8StoredAnchors(file: url, section: target.section, position: location, annotation: annotation,
                                            expectedPoint: offset..<offset, expectedSelection: longRange)
            for (width, textSize) in [(420.0, 100), (680.0, 160)] {
                var appearance = ReaderWebAppearance(columns: .single)
                appearance.textSize = textSize
                let layout = try ReaderEPUBLayout(package: publication, chapter: note,
                    configuration: .init(viewport: .init(width: width, height: 530), appearance: appearance))
                let page = layout.pageIndex(forLogicalOffset: offset)!
                precondition(layout.visibleText(onPage: page).contains("The exact footnote target."))
            }
            print("Native KF8 saved both original fragment endpoints, verified full quotations and restored after Core Text reflow")
            return
        }
        preconditionFailure("Native KF8 chapter did not contain the footnote reference")
    }

    @MainActor
    private static func checkKF8StoredAnchors(file: URL, section: Int, position: ReaderLocation, annotation: ReaderLocation,
                                              expectedPoint: Range<Int>, expectedSelection: Range<Int>) async throws {
        let root = file.deletingLastPathComponent().appending(path: "KF8 Source Anchor Library")
        let library = ReaderLibrary(root: root.appending(path: "Origin"))
        let book = try await library.importBook(from: file)
        var savedPosition = position
        savedPosition.publicationRevision = book.id
        var savedAnnotation = annotation
        savedAnnotation.publicationRevision = book.id
        _ = try await library.savePosition(savedPosition, for: book.id, reachedEnd: false)
        let bookmark = ReaderBookmark(bookID: book.id, location: savedPosition, title: "Source byte bookmark")
        try await library.addBookmark(bookmark)
        let mark = ReaderTextMark(bookID: book.id, location: savedAnnotation, color: .yellow)
        try await library.saveTextMark(mark)

        let replica = ReaderLibrary(root: root.appending(path: "Replica"))
        let changes = try await library.pendingCloudChanges()
        try await replica.stageCloudChanges(changes.map { .init(change: $0, systemFields: Data([1])) })
        _ = try await replica.advanceCloudCheckpoint("kf8-source", to: Data([1]))
        let receivedFile = try await replica.installCloudFile(file, for: book)
        let replicaBook = try await replica.snapshot()
        let replicaMarks = try await replica.textMarks(for: book.id)
        precondition(replicaBook.books.first?.location == savedPosition && replicaBook.bookmarks == [bookmark])
        precondition(replicaMarks == [mark])
        let received = try ReaderKF8ReflowPublication(file: receivedFile).chapter(at: section)
        precondition(ReaderEPUBAnchor.resolve(replicaBook.bookmarks[0].location, in: received, revision: book.id) == expectedPoint)
        precondition(ReaderEPUBAnchor.resolve(replicaMarks[0].location, in: received, revision: book.id) == expectedSelection)
        print("KF8 source endpoints survived SQLite storage, catalog replication and opening the received original")
    }

    @MainActor
    private static func checkFootnoteNavigation(_ file: URL) async throws {
        let browser = try await openPublicationFixture(file)
        let result = try await browser.callAsyncJavaScript("""
            const reader = document.querySelector('foliate-view');
            const renderer = reader.renderer;
            const sectionIndex = () => renderer.getContents()[0]?.index;
            const kindle = format === 'azw3';
            const findReference = doc => Array.from(doc.links).find(a => a.textContent === 'Note one');
            let originIndex;
            for (const [index, section] of reader.book.sections.entries()) {
                if (section.createDocument && findReference(await section.createDocument())) {
                    originIndex = index;
                    break;
                }
            }
            if (originIndex == null) return 'reference missing';
            await renderer.goTo({index: originIndex, anchor: findReference});
            const reference = findReference(renderer.getContents()[0].doc);
            const href = reference.getAttribute('href');
            const start = renderer.start;
            const cfi = reader.lastLocation.cfi;
            reference.click();
            for (let i = 0; i < 80; i++) {
                if (sectionIndex() !== originIndex && reader.lastLocation.range.toString().includes('The exact footnote target.')) break;
                await new Promise(resolve => setTimeout(resolve, 50));
            }
            const noteIndex = sectionIndex();
            if (noteIndex === originIndex || !reader.lastLocation.range.toString().includes('The exact footnote target.')) {
                return 'footnote did not come into view';
            }
            await window.reader.navigate('back');
            const atOrigin = () => sectionIndex() === originIndex && renderer.start === start && reader.lastLocation.cfi === cfi;
            if (!atOrigin() || !reader.history.canGoForward) return 'back did not restore the reference';
            const broken = kindle ? [href + 'Z', href + '#suffix', href.replace('fid:', 'fid:Z'),
                href.replace(/off:.*/, 'off:VVVVVVVVVV')] : ['notes.xhtml#missing', 'nav.xhtml', 'missing.xhtml'];
            for (const target of broken) {
                await window.reader.navigate('location', target);
                if (!atOrigin() || !reader.history.canGoForward || reader.history.canGoBack) {
                    return 'invalid internal link changed the viewport or history';
                }
            }
            await window.reader.navigate('forward');
            if (sectionIndex() !== noteIndex) return 'forward did not restore the note';
            const originSection = reader.book.sections[originIndex];
            const load = originSection.load;
            originSection.load = async () => { await new Promise(resolve => setTimeout(resolve, 250)); return load(); };
            await Promise.all([window.reader.navigate('back'), window.reader.navigate('forward')]);
            return sectionIndex() === noteIndex && reader.history.canGoBack && !reader.history.canGoForward
                ? 'ok' : 'rapid back and forward finished out of order';
            """, arguments: ["format": file.pathExtension], in: nil, contentWorld: .page)
        precondition(result as? String == "ok", "Footnote history: \(String(describing: result))")
        print("\(file.pathExtension.uppercased()) footnote round trip, invalid fragments and ordered history passed")
        if file.pathExtension == "azw3" {
            try await checkKF8RecordReads(browser)
            try await checkLegacyKF8Bookmark(browser, file: file)
        }
    }

    @MainActor
    private static func checkLegacyKF8Bookmark(_ browser: WKWebView, file: URL) async throws {
        let saved = try await browser.callAsyncJavaScript("""
            const reader = document.querySelector('foliate-view');
            const passage = 'The exact footnote target.';
            for (const [index, section] of reader.book.sections.entries()) {
                if (!section.createDocument) continue;
                const doc = await section.createDocument();
                const paragraph = [...doc.querySelectorAll('p')].find(node => node.textContent === passage);
                if (!paragraph?.firstChild) continue;
                const range = doc.createRange();
                range.setStart(paragraph.firstChild, 0);
                range.setEnd(paragraph.firstChild, passage.length);
                return { resource: String(section.id), selector: reader.getCFI(index, range), quote: passage };
            }
            return null;
            """, in: nil, contentWorld: .page)
        guard let fields = saved as? [String: String], let path = fields["resource"], let index = Int(path),
              let selector = fields["selector"], let quote = fields["quote"] else {
            preconditionFailure("The legacy Kindle reader did not produce a saved position")
        }
        let publication = try ReaderKF8ReflowPublication(file: file)
        let chapter = try publication.chapter(at: index)
        let fingerprint = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        let savedMark = ReaderLocation(selector: selector, resource: path, selectorVersion: 1,
                                       publicationRevision: fingerprint, quote: quote)
        let range = ReaderEPUBAnchor.resolve(savedMark, in: chapter, revision: fingerprint)
        let citation = ReaderAICitationTarget(label: "Legacy KF8", anchor: .web(savedMark), text: quote)
        let cited = citation.reflowRange(in: chapter, revision: fingerprint, spineID: publication.spine[index].resource.id)
        precondition(cited != nil && cited == range, "The native KF8 reader did not resolve the old citation")
        precondition(range.map { (chapter.text.string as NSString).substring(with: NSRange($0)) } == quote)
        var savedViewport = savedMark
        savedViewport.sectionProgression = 0.5
        savedViewport.selector = nil
        let point = ReaderEPUBAnchor.resolve(savedViewport, in: chapter, revision: fingerprint)
        precondition(point?.lowerBound == range?.lowerBound && point?.isEmpty == true)
        print("Legacy WebKit KF8 bookmark and quote-only viewport restored in the native chapter")
    }

    @MainActor
    private static func checkKF8RecordReads(_ browser: WKWebView) async throws {
        let result = try await browser.callAsyncJavaScript("""
            const book = document.querySelector('foliate-view').book;
            const mobi = book.mobi;
            const count = mobi.headers.palmdoc.numTextRecords;
            const records = await Promise.all(Array.from({length: count}, (_, i) => mobi.loadText(i)));
            const bytes = new Uint8Array(await new Blob(records).arrayBuffer());
            const fdst = new DataView(await mobi.loadRecord(mobi.headers.kf8.fdst));
            const end = fdst.getUint32(12 + 8 * (fdst.getUint32(8) - 1) + 4);
            for (const start of [0, end - 6000]) {
                const cold = await new book.constructor(mobi).init();
                let first = true;
                cold.mobi = Object.create(mobi);
                cold.mobi.loadText = async index => {
                    if (first) {
                        first = false;
                        await new Promise(resolve => setTimeout(resolve, 30));
                        throw new Error('injected record read failure');
                    }
                    return mobi.loadText(index);
                };
                const failed = cold.loadRaw(start, start + 6000).then(() => false, () => true);
                const pending = cold.loadRaw(start + 100, start + 5800);
                if (!await failed) return 'fault not triggered';
                const retried = await cold.loadRaw(start, start + 6000);
                for (const [actual, offset, size] of [[await pending, start + 100, 5700], [retried, start, 6000]]) {
                    if (actual.length !== size || !actual.every((v, i) => v === bytes[offset + i])) {
                        return 'interleaved or missing text records at ' + start;
                    }
                }
            }
            return 'ok';
            """, arguments: [:], in: nil, contentWorld: .page)
        precondition(result as? String == "ok", "KF8 record cache: \(String(describing: result))")
        print("KF8 concurrent reads and failed-record retries matched decompressed bytes at both ends")
    }

    @MainActor
    private static func checkRubySearch(in root: URL) async throws {
        let chapter = """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Ruby</title></head>
            <body><p>Visit <ruby>東<rp>(</rp><rt>とう</rt><rp>)</rp>京<rt>きょう</rt></ruby> today.</p>
            <p hidden="hidden"><ruby>隠<rt>hidden-pronunciation</rt></ruby></p></body></html>
            """
        let file = try makeEPUB(in: root, name: "Ruby Search", chapterMarkup: chapter)
        let browser = try await openPublicationFixture(file)
        let value = try await browser.callAsyncJavaScript("return await window.reader.searchChapterBatch(0, 0)",
                                                          arguments: [:], in: nil, contentWorld: .page)
        let payload = value as? [String: Any]
        guard let passages = payload?["passages"] as? [String], payload?["done"] as? Bool == true else {
            preconditionFailure("The EPUB search index received no chapter")
        }
        precondition(passages == ["Visit 東京 today.", "とう", "きょう"], "Unexpected ruby passages: \(passages)")
        let library = ReaderLibrary(root: root.appending(path: "Ruby Index"))
        let book = try await library.importBook(from: file)
        let index = ReaderSearchDocument(bookID: book.id, fingerprint: book.id, format: .epub)
        try await library.indexSearchUnit(0, passages: passages, in: index)
        let body = try await library.searchIndexedText("東京", in: index, unit: nil, limit: 8)
        let ruby = try await library.searchIndexedText("とう", in: index, unit: nil, limit: 8)
        precondition(body.count == 1 && ruby.count == 1)
        for (hit, expected) in [(body[0], 2), (ruby[0], 1)] {
            let result = try await browser.callAsyncJavaScript("""
                const success = await window.reader.goToIndexedSearchHit(0, passage, offset, length, match);
                const contents = document.querySelector('foliate-view').renderer.getContents()[0];
                const overlay = contents.overlayer.element.querySelectorAll('rect');
                if (!success || overlay.length !== expected) return 'wrong number of outlined text runs';
                const ruby = contents.doc.querySelector('ruby');
                const rt = ruby.querySelector('rt');
                const nodes = expected === 2
                    ? Array.from(ruby.childNodes).filter(node => node.nodeType === Node.TEXT_NODE)
                    : [rt.firstChild];
                const correct = nodes.every((node, index) => {
                    const range = contents.doc.createRange();
                    range.selectNodeContents(node);
                    const bounds = range.getBoundingClientRect();
                    const box = overlay[index];
                    return Math.abs(Number(box.getAttribute('x')) - bounds.left) < 0.05
                        && Math.abs(Number(box.getAttribute('y')) - bounds.top) < 0.05
                        && Math.abs(Number(box.getAttribute('width')) - bounds.width) < 0.05;
                });
                window.reader.clearIndexedSearch();
                return correct && !contents.overlayer.element.querySelector('rect') ? 'ok' : 'incorrect search overlay';
                """, arguments: ["passage": hit.passage, "offset": hit.range.location,
                                   "length": hit.range.length, "match": hit.match, "expected": expected],
                in: nil, contentWorld: .page)
            precondition(result as? String == "ok", "Ruby search: \(String(describing: result))")
        }
        print("EPUB ruby base text, annotation search and exact overlays passed")
    }

    @MainActor
    private static func checkWebSearchNavigation(in root: URL) async throws {
        func chapter(_ html: String) -> String { "<html><body>\(html)</body></html>" }
        let filler = String(repeating: "<p>Repeated paragraph filling the earlier pages of the chapter.</p>", count: 110)
        let source = try makeEPUB(in: root, name: "Web Search Navigation", chapterMarkup: chapter("<p>Original position.</p>"),
                                  additionalChapters: [chapter(filler + "<p>First target.</p>"), chapter("<p>Second target.</p>")])
        let capture = SearchLocationCapture()
        let browser = try await openPublicationFixture(source, handler: capture, width: 520)
        let result = try await browser.callAsyncJavaScript("""
            const api = window.reader;
            const view = document.querySelector('foliate-view');
            const renderer = view.renderer;
            const move = renderer.goTo.bind(renderer);
            const first = (await api.searchChapterBatch(1, 0)).passages;
            const passage = first.indexOf('First target.');
            const initial = view.lastLocation.cfi;
            const hasBack = view.history.canGoBack;
            const hasForward = view.history.canGoForward;
            if (passage < 0) return 'missing test passage';
            const visibleChapter = () => renderer.getContents()[0]?.index;
            function afterFirstLanding() {
                let landed, resume;
                const arrived = new Promise(resolve => { landed = resolve; });
                const released = new Promise(resolve => { resume = resolve; });
                renderer.goTo = async target => {
                    const result = await move(target);
                    if (target.index === 1) {
                        renderer.goTo = move;
                        landed();
                        await released;
                    }
                    return result;
                };
                return { arrived, resume };
            }
            const aborted = afterFirstLanding();
            const canceled = api.goToIndexedSearchHit(1, passage, 0, 13, 'First target.', 'cancel');
            await aborted.arrived;
            const reachedFirst = visibleChapter() === 1;
            api.cancelIndexedSearchHit('cancel');
            aborted.resume();
            if (await canceled !== 'superseded' || !reachedFirst || visibleChapter() !== 0
                    || view.lastLocation.cfi !== initial || view.history.canGoBack !== hasBack
                    || view.history.canGoForward !== hasForward) return 'cancel did not restore the original viewport';

            renderer.goTo = target => move(target.index === 1
                ? { ...target, anchor: doc => { target.anchor(doc); return 0; } } : target);
            const missed = await api.goToIndexedSearchHit(1, passage, 0, 13, 'First target.', 'offscreen');
            renderer.goTo = move;
            if (missed !== false || visibleChapter() !== 0 || view.history.canGoBack !== hasBack)
                return 'an offscreen match was committed';

            const delayed = afterFirstLanding();
            const replaced = api.goToIndexedSearchHit(1, passage, 0, 13, 'First target.', 'obsolete');
            await delayed.arrived;
            const replacement = api.goToIndexedSearchHit(2, 0, 0, 14, 'Second target.', 'replacement');
            api.cancelIndexedSearchHit('obsolete');
            delayed.resume();
            if (await replaced !== 'superseded' || await replacement !== true || visibleChapter() !== 2
                    || view.history.previous !== initial) return 'replacement recorded a provisional origin';
            if (renderer.getContents()[0].overlayer.element.querySelectorAll('rect').length !== 1)
                return 'replacement did not outline the matching run';
            await api.navigate('back');
            if (visibleChapter() !== 0 || view.lastLocation.cfi !== initial || !view.history.canGoForward)
                return 'history did not return to the pre-search location';
            return 'ok';
            """, in: nil, contentWorld: .page)
        guard result as? String == "ok" else {
            throw ReaderFailure.storage("Web search navigation: \(String(describing: result))")
        }
        for _ in 0..<100 where !capture.positions.contains(where: { $0.resource == "chapter-3.xhtml" && $0.reading }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !capture.positions.contains(where: { $0.resource == "chapter-2.xhtml" }),
              capture.positions.filter({ $0.reading && $0.resource == "chapter-3.xhtml" }).count == 1 else {
            throw ReaderFailure.storage("Unexpected location reports during Web search: \(capture.positions)")
        }
        print("Web search suppressed provisional positions, restored the origin on cancellation and verified the replacement in the viewport")
    }

    @MainActor
    private final class SearchLocationCapture: NSObject, WKScriptMessageHandler {
        var positions: [(resource: String, reading: Bool)] = []

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? String,
                  let event = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
                  event["event"] as? String == "location",
                  let resource = (event["location"] as? [String: Any])?["resource"] as? String,
                  let reading = event["reading"] as? Bool else { return }
            positions.append((resource, reading))
        }
    }

    @MainActor
    private static func checkNativeRubySearch(in root: URL) async throws {
        let library = ReaderLibrary(root: root.appending(path: "Native Ruby Index"))
        for mode in ["horizontal-tb", "vertical-rl", "vertical-lr"] {
            let markup = """
            <html><head><style>body { writing-mode: \(mode); font-size: 30px; }</style></head><body>
            <p>甲<ruby>東京<rt id="first">とうきょう</rt></ruby>乙<ruby>東京<rt id="second">とうきょう</rt></ruby>丙</p>
            <p hidden="hidden"><ruby>隠<rt>hidden-pronunciation</rt></ruby></p></body></html>
            """
            let file = try makeEPUB(in: root, name: "Native Ruby Search \(mode)", chapterMarkup: markup)
            let book = try await library.importBook(from: file)
            let package = try ReaderEPUBPackage(file: file)
            let chapter = try package.chapter(at: 0)
            let oldIndex = ReaderSearchDocument(bookID: book.id, fingerprint: book.id, format: .epub, textVersion: 3)
            let index = ReaderSearchDocument(bookID: book.id, fingerprint: book.id, format: .epub,
                                             textVersion: ReaderEPUBChapter.searchTextVersion)
            try await library.indexSearchUnit(0, passages: [chapter.text.string], in: oldIndex)
            let existing = try await library.indexedSearchUnits(for: index)
            precondition(existing.isEmpty)
            let passages = chapter.searchPassages()
            precondition(passages == ["甲東京乙東京丙", "とうきょう", "とうきょう"])
            try await library.indexSearchUnit(0, passages: passages, in: index)
            let partial = try await library.searchIndexedText("きょう", in: index, unit: nil, limit: 8)
            let full = try await library.searchIndexedText("とうきょう", in: index, unit: nil, limit: 8)
            let base = try await library.searchIndexedText("東京", in: index, unit: nil, limit: 8)
            precondition(partial.count == 2 && full.count == 2 && base.count == 2)

            var appearance = ReaderWebAppearance(columns: .single)
            for size in [100, 140] {
                appearance.textSize = size
                let layout = try ReaderEPUBLayout(package: package, chapter: chapter,
                    configuration: .init(viewport: CGSize(width: 340, height: 360), appearance: appearance))
                for (offset, id) in ["first", "second"].enumerated() {
                    guard case .ruby(let match) = chapter.searchTarget(for: partial[offset]),
                          case .ruby(let whole) = chapter.searchTarget(for: full[offset]),
                          case .body(let bodyRange) = chapter.searchTarget(for: base[offset]),
                          let page = layout.pageIndex(forLogicalOffset: match.base.lowerBound) else {
                        preconditionFailure("Missing native ruby search target")
                    }
                    precondition(match.path == chapter.element(withFragment: id)?.path && match.base == bodyRange && match.range == 2..<5)
                    let partialRects = layout.rubySearchRects(for: match, onPage: page)
                    let wholeRects = layout.rubySearchRects(for: whole, onPage: page)
                    precondition(partialRects.count == 1 && wholeRects.count == 1)
                    let matchRect = partialRects[0]
                    let fullRect = wholeRects[0]
                    precondition(fullRect.insetBy(dx: -0.01, dy: -0.01).contains(matchRect))
                    precondition(mode == "horizontal-tb" ? matchRect.width < fullRect.width : matchRect.height < fullRect.height)
                    let hit = layout.hit(at: CGPoint(x: matchRect.midX, y: matchRect.midY), onPage: page)
                    precondition(hit?.isRuby == true && hit?.source.path.starts(with: match.path) == true)
                    precondition(layout.searchTargetVisibility(.ruby(match), onPage: page, in: matchRect) == true)
                    guard let body = layout.selectionRects(for: bodyRange, onPage: page).first else {
                        preconditionFailure("Missing ruby base rectangles")
                    }
                    let baseViewport = CGRect(x: body.midX - 0.25, y: body.midY - 0.25, width: 0.5, height: 0.5)
                    precondition(layout.searchTargetVisibility(.body(bodyRange), onPage: page, in: baseViewport) == true)
                    precondition(layout.searchTargetVisibility(.ruby(match), onPage: page, in: baseViewport) == false)
                }
            }
        }
        print("Native ruby search rebuilt old indexes and located partial readings independently of base text")
    }

    private static func checkNativeRubyAccessibility(in root: URL) throws {
        let sentence = "先<ruby>東<rt>とう</rt>京<rt>きょう</rt></ruby>再<ruby>日本語<rt>にほんご</rt></ruby>末。"
        let spoken = "先東 (とう)京 (きょう)再日本語 (にほんご)末。"
        let filler = String(repeating: "<p>無注音の本文が次の欄へ続きます。</p>", count: 28)
        for mode in ["horizontal-tb", "vertical-rl", "vertical-lr"] {
            let markup = """
            <html><head><style>body { writing-mode: \(mode); font-size: 28px; }</style></head><body>
            <p>\(sentence)</p>\(filler)<p>甲<ruby>重<rt>chóng</rt></ruby>乙<ruby>重<rt>zhòng</rt></ruby>丙。</p></body></html>
            """
            let file = try makeEPUB(in: root, name: "Ruby speech \(mode)", chapterMarkup: markup)
            let book = try ReaderEPUBPackage(file: file)
            let chapter = try book.chapter(at: 0)
            let expected = chapter.text.string.replacingOccurrences(of: "先東京再日本語末。", with: spoken)
                .replacingOccurrences(of: "甲重乙重丙。", with: "甲重 (chóng)乙重 (zhòng)丙。")
            for size in [100, 155] {
                let layout = try ReaderEPUBLayout(package: book, chapter: chapter,
                    configuration: .init(viewport: CGSize(width: 265, height: 275), appearance: .init(textSize: size, columns: .single)))
                precondition(layout.pages.count > 1)
                let labels = layout.pages.indices.map { layout.accessibilityText(onPage: $0) }.joined()
                precondition(labels == expected, "Ruby speech order in \(mode) at \(size)")
                let visible = layout.pages.indices.map { layout.visibleText(onPage: $0) }.joined()
                precondition(visible == chapter.text.string && !visible.contains("chóng"))
            }
        }

        let fixedMarkup = """
        <html><head><meta name="viewport" content="width=450,height=620"/></head><body>
        <p style="position:absolute;left:35px;top:50px;width:300px">\(sentence)</p>
        <img src="absent.png" alt="Diagram" style="position:absolute;left:35px;top:140px;width:100px;height:70px"/>
        <p style="position:absolute;left:35px;top:240px;width:280px">終頁</p></body></html>
        """
        let fixedFile = try makeEPUB(in: root, name: "Fixed ruby speech", chapterMarkup: fixedMarkup, fixedLayout: true)
        let fixedBook = try ReaderEPUBPackage(file: fixedFile)
        let fixedChapter = try fixedBook.chapter(at: 0)
        let configuration = ReaderEPUBLayout.Configuration(viewport: CGSize(width: 340, height: 380), appearance: .init(columns: .single))
        let fixed = try ReaderEPUBLayout(package: fixedBook, chapter: fixedChapter, configuration: configuration)
        precondition(fixed.accessibilityText(onPage: 0) == "\(spoken)\nDiagram\n終頁")
        precondition(fixed.visibleText(onPage: 0) == fixedChapter.text.string)

        let rows = String(repeating: "<tr><td>Table continuation sample.</td></tr>", count: 24)
        let tableMarkup = """
        <html><body><table><thead><tr><th><ruby>欄<rt>らん</rt></ruby></th></tr></thead>
        <tbody><tr><td id="reading">\(sentence)</td></tr>\(rows)</tbody></table></body></html>
        """
        let tableFile = try makeEPUB(in: root, name: "Table ruby speech", chapterMarkup: tableMarkup)
        let tableBook = try ReaderEPUBPackage(file: tableFile)
        let tableChapter = try tableBook.chapter(at: 0)
        let table = try ReaderEPUBLayout(package: tableBook, chapter: tableChapter, configuration: configuration)
        let tablePages = table.pages.indices.filter { table.pages[$0].table != nil }
        precondition(tablePages.count > 1 && table.pages[tablePages[1]].table!.fragment.cells.contains(where: \.repeatHeading))
        let labels = tablePages.map { table.accessibilityText(onPage: $0) }.joined(separator: " ")
        precondition(labels.components(separatedBy: "らん").count == 2)
        let cells = tablePages.flatMap { table.pages[$0].table!.fragment.cells.filter { $0.source.id == "reading" } }
        precondition(cells.map { table.tableCellText($0) }.joined(separator: " ").contains(spoken))
        let reading = tableChapter.rubyReadings.first { $0.text.string == "にほんご" }!
        let match = ReaderEPUBChapter.RubySearchMatch(path: reading.path, base: reading.base, range: 0..<reading.text.length)
        let index = table.pageIndex(forLogicalOffset: reading.base.lowerBound)!
        let rect = table.rubySearchRects(for: match, onPage: index).first!
        let hit = table.tableHit(at: CGPoint(x: rect.midX, y: rect.midY), onPage: index)
        precondition(hit?.isRuby == true && hit?.source.path.starts(with: reading.path) == true)
        print("Native ruby accessibility retained reading order across pagination, fixed-page alternatives and table continuations")
    }

    @MainActor
    private final class SelectionCapture: NSObject, WKScriptMessageHandler {
        var location: ReaderLocation?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? String,
                  let event = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
                  event["event"] as? String == "selection", let location = event["location"] else { return }
            self.location = try? JSONDecoder().decode(ReaderLocation.self, from: JSONSerialization.data(withJSONObject: location))
        }
    }

    @MainActor
    private static func checkLongSelection(in root: URL) async throws {
        let body = String(repeating: "中英 😀 passage ", count: 450)
        func markup(_ body: String) -> String {
            "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter</title></head><body>"
                + "<p>Before. START<br/>of quotation.</p><p>" + body + "</p><p>END. After.</p></body></html>"
        }
        let first = try makeEPUB(in: root, name: "Long Original", chapterMarkup: markup(body))
        let second = try makeEPUB(in: root, name: "Long Converted", chapterMarkup: markup("<span>" + body + "</span>"),
                                  notesMarkup: markup("Offscreen excerpt"))
        let library = ReaderLibrary(root: root.appending(path: "Long Selection Library"))
        let book = try await library.importBook(from: first)
        let capture = SelectionCapture()
        let browser = try await openPublicationFixture(first, revision: book.id, handler: capture)
        _ = try await browser.callAsyncJavaScript("""
            const doc = document.querySelector('foliate-view').renderer.getContents()[0].doc;
            const paragraphs = doc.querySelectorAll('p');
            const range = doc.createRange();
            range.setStart(paragraphs[0].firstChild, 8);
            range.setEnd(paragraphs[2].firstChild, 4);
            const selection = doc.getSelection();
            selection.removeAllRanges(); selection.addRange(range);
            doc.dispatchEvent(new Event('selectionchange'));
            """, arguments: [:], in: nil, contentWorld: .page)
        for _ in 0..<30 where capture.location == nil { try await Task.sleep(for: .milliseconds(50)) }
        guard let location = capture.location, let extent = location.quoteExtent,
              extent.length > (location.quote?.utf16.count ?? 0) else {
            preconditionFailure("Long selection did not capture its complete extent")
        }
        let mark = ReaderTextMark(bookID: book.id, location: location, color: .yellow)
        try await library.saveTextMark(mark)
        let marks = try await library.textMarks(for: book.id)
        precondition(marks.first?.location == location)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(marks))
        let converted = try await openPublicationFixture(second, revision: "converted")
        let result = try await converted.callAsyncJavaScript("""
            window.reader.setMarks(marks);
            const {doc, overlayer} = document.querySelector('foliate-view').renderer.getContents()[0];
            const paragraphs = doc.querySelectorAll('p');
            const last = doc.createRange();
            last.setStart(paragraphs[2].firstChild, 3); last.setEnd(paragraphs[2].firstChild, 4);
            const rect = last.getBoundingClientRect();
            const [id, range] = overlayer.hitTest({x: rect.x + rect.width / 2, y: rect.y + rect.height / 2});
            return id === marks[0].id && range.startContainer === paragraphs[0].firstChild
                && range.startOffset === 8 && range.endContainer === paragraphs[2].firstChild && range.endOffset === 4;
            """, arguments: ["marks": json], in: nil, contentWorld: .page)
        precondition(result as? Bool == true, "Converted EPUB lost part of a long multi-paragraph highlight")
        var missing = location
        missing.resource = "missing.xhtml"
        missing.chapterPath = nil
        missing.spineID = nil
        let offscreen = ReaderLocation(resource: "notes.xhtml", publicationRevision: "converted", quote: "Offscreen excerpt")
        let later = ReaderTextMark(bookID: book.id, location: offscreen, color: .blue, note: "Footnote",
                                   createdAt: mark.createdAt.addingTimeInterval(2))
        let unknown = ReaderTextMark(bookID: book.id, location: missing, color: .blue, note: "Keep this note",
                                     createdAt: mark.createdAt.addingTimeInterval(3))
        let exported = try await ReaderMarkdownNotes(title: "Export", marks: [unknown, later, mark],
                                                     browser: converted, revision: "converted")
        let recovered = try ReaderRecoveredNote(.init(scope: book.generation, kind: .textMark, id: unknown.id,
                                                      payload: JSONEncoder().encode(unknown), bookTitle: book.title))
        precondition(recovered.reference == String(localized: "Saved excerpt only") && recovered.note == unknown.note)
        let expectedQuotes = ["START\nof quotation.\n" + body + "\nEND.", "Offscreen excerpt", location.quote!]
        let expected = zip([mark, later, unknown], expectedQuotes).map { item, quote in
            var reference = item.createdAt.formatted(date: .abbreviated, time: .shortened)
            if item.id == unknown.id { reference += " · " + String(localized: "Saved excerpt only") }
            return ReaderMarkdownNotes.Entry(reference: reference, quote: quote, note: item.note)
        }
        precondition(exported.data == ReaderMarkdownNotes(title: "Export", entries: expected).data,
                     "Markdown quotes, order or fallback for an unresolved highlight differed")
        _ = try await converted.evaluateJavaScript("""
            document.querySelector('foliate-view').book.sections[1].createDocument = async () => { throw Error('Unreadable chapter') }; true
            """)
        let withDamagedChapter = try await ReaderMarkdownNotes(title: "Export", marks: [later, mark, unknown],
                                                             browser: converted, revision: "converted")
        precondition(withDamagedChapter.data == exported.data, "An unreadable chapter interrupted note export")
        let indexes = try await converted.evaluateJavaScript("document.querySelector('foliate-view').renderer.getContents().map(item => item.index)")
        precondition(indexes as? [Int] == [0], "Export navigated to an offscreen chapter")
        print("Markdown export preserved full multi-paragraph quotations, offscreen notes and unresolved excerpts")
        print("Long mixed-language EPUB selection restored through its final character in a second edition")
    }

    @MainActor
    private static func openPublicationFixture(_ file: URL, revision: String = "fixture",
                                               handler: (any WKScriptMessageHandler)? = nil, position: [String: Any] = [:],
                                               flow: String = "paginated", width: CGFloat = 850, textSize: Int = 100) async throws -> WKWebView {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        let configuration = ReaderWebResources.configuration(file: file, size: Int64(size))!
        if let handler { configuration.userContentController.add(handler, name: "reader") }
        let browser = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 640), configuration: configuration)
        browser.load(URLRequest(url: ReaderWebResources.page))
        for _ in 0..<80 {
            if (try? await browser.evaluateJavaScript("typeof window.reader?.openBook === 'function'")) as? Bool == true {
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try await browser.callAsyncJavaScript("await window.reader.openBook({format, size, revision, position, appearance: {columns: 'single', flow, textSize}})",
                                                 arguments: ["size": size, "revision": revision, "format": file.pathExtension,
                                                             "position": position, "flow": flow, "textSize": textSize], in: nil, contentWorld: .page)
        return browser
    }

    private static func checkCloudOnlyPublication(in root: URL, book: ReaderBook, first: ReaderPendingChange) async throws {
        let peerRoot = root.appending(path: "Another Device")
        let peer = ReaderLibrary(root: peerRoot)
        _ = try await peer.applyCloudCatalogPage([.init(change: first, systemFields: Data())], account: "cover", checkpoint: Data([1]))
        let catalog = try await peer.snapshot()
        precondition(catalog.books == [book] && catalog.localBooks.isEmpty)
        let collection = try await peer.addCollection(name: "Cloud Reading List")
        try await peer.addBooks([book.id], to: collection.id)
        let organized = try await peer.snapshot()
        precondition(organized.entries.map(\.bookID) == [book.id] && organized.localBooks.isEmpty)

        var legacy = try JSONSerialization.jsonObject(with: first.payload!) as! [String: Any]
        for key in ["coverPreview", "originalTitle", "originalAuthor", "language"] { legacy.removeValue(forKey: key) }
        let baseline = try JSONSerialization.data(withJSONObject: legacy)
        legacy["title"] = "Edited on the other device"
        legacy["author"] = "Edited Author"
        legacy["metadataEdited"] = true
        let edited = ReaderPendingChange(kind: .book, id: book.id, version: "001-manual",
                                         payload: try JSONSerialization.data(withJSONObject: legacy))
        var automatic = book
        automatic.title = "Automatically extracted title"
        let preview = try remote(automatic, kind: .book, id: book.id, version: "999-automatic").change
        for (local, remote) in [(edited, preview), (preview, edited)] {
            let merged = try ReaderCloudMerge.merge(local: local, remote: remote, base: baseline)
            let result = try JSONDecoder().decode(ReaderBook.self, from: merged.payload!)
            precondition(result.title == legacy["title"] as? String && result.author == legacy["author"] as? String)
            precondition(result.originalTitle == book.originalTitle && result.coverPreview == book.coverPreview)
        }

        _ = try await peer.applyCloudCatalogPage([.init(change: edited, systemFields: Data())], account: "cover", checkpoint: Data([2]))
        let reopened = try await ReaderLibrary(root: peerRoot).snapshot()
        guard let updated = reopened.books.first else { preconditionFailure("Cloud-only catalog entry was lost") }
        precondition(updated.title == legacy["title"] as? String && updated.author == legacy["author"] as? String)
        precondition(updated.originalTitle == book.originalTitle && updated.originalAuthor == book.originalAuthor
                     && updated.language == book.language && updated.coverPreview == book.coverPreview && reopened.localBooks.isEmpty)
    }

    private static func makeEPUB(in root: URL, name: String, omitChapter: Bool = false,
                                 algorithm: String? = nil, largeResource: Bool = false, damagedCover: Bool = false,
                                 chapterMarkup: String? = nil, notesMarkup: String? = nil,
                                 notesLinear: Bool = false, additionalChapters: [String] = [], navigationLists: String? = nil,
                                 stylesheet: String? = nil, pageDirection: String? = nil, stylesheetPath: String = "layout.css",
                                 fixedLayout: Bool = false, coverInSpine: Bool = false, svgChapter: Bool = false,
                                 coverImage: URL? = nil) throws -> URL {
        let source = root.appending(path: name)
        let target = root.appending(path: "\(name).epub")
        let chapterPath = svgChapter ? "chapter.svg" : "chapter.xhtml"
        let chapterType = svgChapter ? "image/svg+xml" : "application/xhtml+xml"
        let additionalFiles = additionalChapters.indices.map { "chapter-\($0 + 2).xhtml" }
        try FileManager.default.createDirectory(at: source.appending(path: "META-INF"), withIntermediateDirectories: true)
        try Data("application/epub+zip".utf8).write(to: source.appending(path: "mimetype"))
        try Data("""
            <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
              <rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """.utf8).write(to: source.appending(path: "META-INF/container.xml"))
        try Data("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="id">urn:uuid:e52a5ab8-63b9-45fd-8782-3d49e4a639d6</dc:identifier>
                <dc:title id="subtitle">副标题</dc:title><dc:title id="main">书内标题</dc:title>
                <meta refines="#main" property="title-type">main</meta>
                <dc:creator>Archive Author</dc:creator><dc:language>zh</dc:language>
                <meta property="dcterms:modified">2026-12-04T00:00:00Z</meta>
                \(fixedLayout ? #"<meta property="rendition:layout">pre-paginated</meta>"# : "")
              </metadata>
              <manifest>
                <item id="chapter" href="\(chapterPath)" media-type="\(chapterType)"/>
                <item id="cover" href="cover.png" media-type="image/png" properties="cover-image"/>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                \(notesMarkup == nil ? "" : #"<item id="notes" href="notes.xhtml" media-type="application/xhtml+xml"/>"#)
                \(additionalFiles.enumerated().map { #"<item id="extra\#($0.offset)" href="\#($0.element)" media-type="application/xhtml+xml"/>"# }.joined())
                \(stylesheet == nil ? "" : #"<item id="css" href="\#(stylesheetPath)" media-type="text/css"/>"#)
              </manifest>
              <spine\(pageDirection.map { #" page-progression-direction="\#($0)""# } ?? "")>
                <itemref idref="chapter"/>\(coverInSpine ? #"<itemref idref="cover"/>"# : "")
                \(notesMarkup == nil ? "" : #"<itemref idref="notes" linear="\#(notesLinear ? "yes" : "no")"\#(fixedLayout ? #" properties="rendition:layout-reflowable""# : "")/>"#)
                \(additionalFiles.indices.map { #"<itemref idref="extra\#($0)"/>"# }.joined())
              </spine>
            </package>
            """.utf8).write(to: source.appending(path: "book.opf"))
        let lists = navigationLists ?? #"<nav epub:type="toc"><ol><li><a href="\#(chapterPath)">Chapter</a></li></ol></nav>"#
        let navigation = """
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
              <head><title>Contents</title></head>
              <body>\(lists)</body>
            </html>
            """
        try Data(navigation.utf8).write(to: source.appending(path: "nav.xhtml"))
        let cover = source.appending(path: "cover.png")
        if damagedCover {
            try Data("Unreadable cover".utf8).write(to: cover)
        } else if let coverImage {
            try FileManager.default.copyItem(at: coverImage, to: cover)
        } else {
            try makePublicationCover(cover)
        }
        var entries = ["META-INF/container.xml", "book.opf", "nav.xhtml", "cover.png"]
        if let stylesheet {
            let location = source.appending(path: stylesheetPath)
            try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(stylesheet.utf8).write(to: location)
            entries.append(stylesheetPath)
        }
        if !omitChapter {
            let chapter = chapterMarkup ?? "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter</title></head><body><p>Sample text</p></body></html>"
            try Data(chapter.utf8).write(to: source.appending(path: chapterPath))
            entries.append(chapterPath)
        }
        if let notesMarkup {
            try Data(notesMarkup.utf8).write(to: source.appending(path: "notes.xhtml"))
            entries.append("notes.xhtml")
        }
        for (path, markup) in zip(additionalFiles, additionalChapters) {
            try Data(markup.utf8).write(to: source.appending(path: path))
            entries.append(path)
        }
        if let algorithm {
            try Data("""
                <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <EncryptedData xmlns="http://www.w3.org/2001/04/xmlenc#">
                    <EncryptionMethod Algorithm="\(algorithm)"/><CipherData><CipherReference URI="font.otf"/></CipherData>
                  </EncryptedData>
                </encryption>
                """.utf8).write(to: source.appending(path: "META-INF/encryption.xml"))
            entries.append("META-INF/encryption.xml")
        }
        if largeResource {
            let resource = source.appending(path: "large.bin")
            try Data().write(to: resource)
            let output = try FileHandle(forWritingTo: resource)
            try output.truncate(atOffset: UInt64(48 * 1024 * 1024 + 1))
            try output.close()
            entries.append("large.bin")
        }
        try zipEPUB(target, source: source, entries: entries)
        return target
    }

    private static func zipEPUB(_ target: URL, source: URL, entries: [String]) throws {
        for args in [["-0", "mimetype"], entries] {
            let zip = Process()
            zip.currentDirectoryURL = source
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.arguments = ["-q", "-X", target.path] + args
            try zip.run()
            zip.waitUntilExit()
            precondition(zip.terminationReason == .exit && zip.terminationStatus == EXIT_SUCCESS)
        }
    }

    private static func makePublicationCover(_ url: URL) throws {
        guard let canvas = CGContext(data: nil, width: 80, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let target = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        canvas.setFillColor(red: 0.12, green: 0.25, blue: 0.72, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 80, height: 160))
        canvas.setFillColor(red: 0.92, green: 0.71, blue: 0.16, alpha: 1)
        canvas.fill(CGRect(x: 15, y: 44, width: 50, height: 72))
        guard let image = canvas.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
    }

    #if READER_LIBRARY_TESTS
    private static func checkSQLiteFullRecovery(root: URL) async throws {
        let original = try await ReaderLibrary(root: root).addCollection(name: "Saved Collection")
        do {
            let database = try ReaderDatabase(url: root.appending(path: "Library.sqlite"))
            try database.preventPageGrowthForTesting()
            let before = try database.pendingChanges(limit: 100)
            do {
                try database.transaction {
                    let preceding = ReaderCollection(name: "Partially Written Collection")
                    try database.save(preceding, kind: .collection, id: preceding.id)
                    var oversized = original
                    oversized.name = String(repeating: "large data ", count: 32_768)
                    try database.save(oversized, kind: .collection, id: oversized.id)
                }
                preconditionFailure("The write unexpectedly succeeded with SQLite at its page limit")
            } catch ReaderFailure.insufficientStorage {}
            let collections = try database.read(.collection, as: ReaderCollection.self)
            let after = try database.pendingChanges(limit: 100)
            precondition(collections.map(\.name) == [original.name] && after == before)
        }
        let reopened = ReaderLibrary(root: root)
        try await reopened.renameCollection(original, name: "Saved After Recovery")
        let recovered = try await reopened.snapshot()
        precondition(recovered.collections.first?.name == "Saved After Recovery")
    }
    #endif

    @MainActor
    private static func checkPDFRevisions(_ library: ReaderLibrary, book: ReaderBook, original: URL,
                                          inserting: URL, in directory: URL) async throws {
        guard let pdf = PDFDocument(url: original), let pages = PDFDocument(url: inserting) else {
            preconditionFailure("PDF fixtures could not be opened")
        }
        let sourcePages = ReaderPDFAnchor.originalPages(count: pdf.pageCount)
        let first = sourcePages[0], second = sourcePages[1]
        let field = PDFAnnotation(bounds: CGRect(x: 20, y: 170, width: 130, height: 24),
                                  forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "ResearchName"
        field.widgetStringValue = "Edited form value"
        pdf.page(at: 1)?.addAnnotation(field)
        let rotated = try ReaderPDFEditing.apply(.rotate([second], 90), document: pdf, pageIDs: sourcePages)
        let moved = try ReaderPDFEditing.apply(.move([second], .earlier), document: pdf, pageIDs: rotated)
        precondition(moved == [second, first] && pdf.page(at: 0)?.rotation == 90)
        precondition(ReaderPDFAnchor.index(in: moved, id: nil, legacyIndex: 1) == 0)
        precondition(ReaderPDFAnchor.pageID(for: .init(pageIndex: 1)) == second)
        precondition(ReaderPDFAnchor.pageID(for: .init(pageIndex: 0, pdfPageID: second)) == second)
        let blank = try ReaderPDFEditing.apply(.blank(after: second), document: pdf, pageIDs: moved)
        precondition(blank.count == 3 && blank[0] == second && blank[2] == first)
        let assembled = try ReaderPDFEditing.apply(.insert(pages, after: first), document: pdf, pageIDs: blank)
        precondition(assembled.count == 6 && Set(assembled).count == 6)
        let output = directory.appending(path: "Edited.pdf")
        precondition(pdf.write(to: output))
        let revision = try await library.savePDFRevision(from: output, bookID: book.id,
                                                        expectedParent: nil, pages: assembled)
        let originalURL = try await library.file(for: book)
        let revisionURL = try await library.file(for: revision)
        let identical = try Data(contentsOf: originalURL) == Data(contentsOf: original)
        precondition(identical)
        guard let reopened = PDFDocument(url: revisionURL), let editedPage = reopened.page(at: 0) else {
            preconditionFailure("Saved revision could not be opened")
        }
        precondition(reopened.pageCount == 6 && editedPage.rotation == 90)
        precondition(editedPage.annotations.first { $0.fieldName == "ResearchName" }?.widgetStringValue
            == "Edited form value")
        let latest = try await library.snapshot()
        precondition(latest.books.first { $0.id == book.id }?.pdfRevisionID == revision.id)
        precondition(latest.bookmarks.first.flatMap {
            ReaderPDFAnchor.index(in: revision.pages, id: $0.location.pdfPageID, legacyIndex: $0.location.pageIndex)
        } == 0)
        let removed = try ReaderPDFEditing.apply(.delete([second]), document: reopened, pageIDs: assembled)
        precondition(ReaderPDFAnchor.index(in: removed, id: second, legacyIndex: 1) == nil)
        let missingPosition = ReaderLocation(pageIndex: 1, pdfPageID: second, progression: 0.8)
        precondition(ReaderPDFAnchor.nearbyIndex(in: removed, location: missingPosition) == 3)
        let secondOutput = directory.appending(path: "Edited Again.pdf")
        precondition(reopened.write(to: secondOutput))
        do {
            _ = try await library.savePDFRevision(from: secondOutput, bookID: book.id, expectedParent: nil, pages: removed)
            preconditionFailure("A stale parent overwrote the current revision")
        } catch ReaderFailure.pdfRevisionChanged {}
        let next = try await library.savePDFRevision(from: secondOutput, bookID: book.id,
                                                    expectedParent: revision.id, pages: removed)
        precondition(next.parentID == revision.id)
        try await library.choosePDFRevision(revision.id, for: book.id, expected: next.id)
        let retained = try await library.pdfRevisions(for: book.id)
        precondition(Set(retained.map(\.id)) == [revision.id, next.id])

        let peer = ReaderLibrary(root: directory.appending(path: "PeerPDFLibrary"))
        var remoteBook = book
        remoteBook.pdfRevisionID = revision.id
        let bookmark = ReaderBookmark(bookID: book.id, location: .init(pageIndex: 0, pdfPageID: second),
                                      title: "Reordered page")
        let annotation = ReaderPDFMark(bookID: book.id, pageIndex: 0, pageID: second,
                                       bounds: CGRect(x: 10, y: 20, width: 20, height: 20),
                                       kind: .note, contents: "Keep this with the book")
        try await peer.stageCloudChanges([
            remote(remoteBook, kind: .book, id: book.id, version: "current-revision"),
            remote(revision, kind: .pdfRevision, id: revision.id, version: "revision-asset"),
            remote(bookmark, kind: .bookmark, id: bookmark.id, version: "saved-bookmark"),
            remote(annotation, kind: .pdfMark, id: annotation.id, version: "saved-annotation"),
        ])
        _ = try await peer.advanceCloudCheckpoint("owner", to: Data([1]))
        _ = try await peer.installCloudFile(original, for: remoteBook)
        let partial = try await peer.snapshot()
        precondition(partial.localOriginals == [book.id] && partial.localBooks.isEmpty)
        precondition(partial.cloudBooks == [book.id])
        do {
            _ = try await peer.installCloudRevision(original, for: revision)
            preconditionFailure("A mismatched revision was accepted")
        } catch ReaderFailure.invalidCloudData {}
        _ = try await peer.installCloudRevision(revisionURL, for: revision)
        let ready = try await peer.snapshot()
        precondition(ready.localBooks == [book.id])

        let historical = try await peer.savePDFRevision(from: secondOutput, bookID: book.id,
                                                        expectedParent: revision.id, pages: removed)
        try await peer.choosePDFRevision(revision.id, for: book.id, expected: historical.id)
        for change in try await peer.pendingCloudChanges(batch: .catalog) {
            _ = try await peer.prepareCloudUpload(for: change)
            try await peer.acknowledgeCloudChange(change, systemFields: Data([2]))
        }
        let peerOriginal = try await peer.file(for: remoteBook)
        let peerRevision = try await peer.file(for: revision)
        let peerHistory = try await peer.file(for: historical)
        do {
            try await peer.removeDownloadedFile(remoteBook)
            preconditionFailure("Removed an unconfirmed historical revision")
        } catch ReaderFailure.cloudFileNotReady {}
        precondition([peerOriginal, peerRevision, peerHistory].allSatisfy {
            FileManager.default.isReadableFile(atPath: $0.path)
        })
        for change in try await peer.pendingCloudChanges(batch: .revisions) {
            _ = try await peer.prepareCloudUpload(for: change)
            try await peer.acknowledgeCloudChange(change, systemFields: Data([3]))
        }

        var other = try await library.importBook(from: inserting)
        let shared = ReaderPDFRevision(id: UUID().uuidString, bookID: other.id, parentID: nil, file: historical.file,
                                       pages: historical.pages, createdAt: .now)
        other.pdfRevisionID = shared.id
        try await peer.stageCloudChanges([
            remote(other, kind: .book, id: other.id, version: "second-book"),
            remote(shared, kind: .pdfRevision, id: shared.id, version: "shared-revision"),
        ])
        _ = try await peer.advanceCloudCheckpoint("owner", to: Data([4]))
        _ = try await peer.installCloudFile(inserting, for: other)
        do {
            let lease = try await peer.acquireReadingLease(for: book.generation)
            do {
                try await peer.removeDownloadedFile(remoteBook)
                preconditionFailure("Removed the files of an open book")
            } catch ReaderFailure.bookOpenForReading {}
            withExtendedLifetime(lease) {}
        }
        try await peer.removeDownloadedFile(remoteBook)
        let reopenedPeer = ReaderLibrary(root: directory.appending(path: "PeerPDFLibrary"))
        let evicted = try await reopenedPeer.snapshot()
        precondition(evicted.cloudBooks == [book.id, other.id] && evicted.localBooks == [other.id])
        precondition(evicted.booksWithRemovableFiles == [other.id])
        let annotations = try await reopenedPeer.pdfMarks(for: book.id)
        precondition(evicted.bookmarks == [bookmark] && annotations == [annotation])
        precondition(!FileManager.default.fileExists(atPath: peerOriginal.path)
                     && !FileManager.default.fileExists(atPath: peerRevision.path))
        let otherRevision = try await peer.file(for: shared)
        precondition(otherRevision == peerHistory && FileManager.default.isReadableFile(atPath: revisionURL.path))
        let outbox = try await peer.pendingCloudChanges()
        precondition(outbox.isEmpty)

        _ = try await peer.installCloudRevision(revisionURL, for: revision)
        let revisionOnly = try await peer.snapshot()
        precondition(!revisionOnly.localBooks.contains(book.id) && !revisionOnly.localOriginals.contains(book.id)
                     && revisionOnly.booksWithRemovableFiles.contains(book.id))
        try await peer.removeDownloadedFile(remoteBook)
        precondition(!FileManager.default.fileExists(atPath: peerRevision.path))
        _ = try await peer.installCloudFile(original, for: remoteBook)
        let redownloaded = try await peer.installCloudRevision(revisionURL, for: revision)
        let redownloadedBytes = try Data(contentsOf: redownloaded)
        let originalRevisionBytes = try Data(contentsOf: revisionURL)
        precondition(redownloadedBytes == originalRevisionBytes)
    }

    @MainActor
    private static func checkEditedPDFDestinations(in root: URL, host: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Linked Pages.pdf")
        try makeLinkedPDF().write(to: source)
        guard let extract = PDFDocument(url: source) else { preconditionFailure("Could not open linked fixture") }
        let originalIDs = ReaderPDFAnchor.originalPages(count: 3)
        let group = PDFOutline()
        group.label = "Heading without a target"
        let child = PDFOutline()
        child.label = "Link to third page"
        child.destination = PDFDestination(page: extract.page(at: 2)!, at: CGPoint(x: 24, y: 52))
        group.insertChild(child, at: 0)
        if let outline = extract.outlineRoot { outline.insertChild(group, at: outline.numberOfChildren) }
        let note = PDFAnnotation(bounds: CGRect(x: 85, y: 60, width: 20, height: 20), forType: .text, withProperties: nil)
        note.contents = "Kept with the opening page"
        extract.page(at: 0)?.addAnnotation(note)
        let moved = try ReaderPDFEditing.apply(.move([originalIDs[2]], .earlier), document: extract, pageIDs: originalIDs)
        let movedData = try ReaderPDFExportData.representation(of: extract)
        guard let reordered = PDFDocument(data: movedData) else {
            preconditionFailure("Could not reopen reordered pages")
        }
        func labels(_ doc: PDFDocument) -> [String] { (0..<doc.pageCount).compactMap { doc.page(at: $0)?.label } }
        precondition(labels(reordered) == ["iv", "附A", "v"])
        let movedTarget = reordered.page(at: 0)?.annotations.first { $0.bounds.minY == 20 }?.destination?.page
        precondition(movedTarget?.bounds(for: .mediaBox).width == 220)
        let result = try await ReaderPDFEditing.exportPages(.extract(Set(originalIDs.prefix(2))), source: movedData, pageIDs: moved)
        guard case .extracted(let subset) = result, let extracted = PDFDocument(data: subset),
              let linkPage = extracted.page(at: 0), let survivingPage = extracted.page(at: 1),
              let rootOutline = extracted.outlineRoot else {
            preconditionFailure("Could not reopen extracted pages and outline")
        }
        precondition(labels(extracted) == ["iv", "v"])
        let keptLink = linkPage.annotations.first { $0.bounds.minY == 45 }
        let external = linkPage.annotations.first { $0.bounds.minY == 70 }?.action as? PDFActionURL
        precondition(keptLink?.destination?.page === survivingPage && external?.url?.absoluteString == "https://example.com/")
        precondition(!linkPage.annotations.contains { $0.bounds.minY == 20 })
        precondition(linkPage.annotations.filter { $0.type == "Text" && $0.contents == note.contents }.count == 1)
        let heading = rootOutline.child(at: 0)
        precondition(rootOutline.numberOfChildren == 1 && heading?.label == "Third page" && heading?.destination == nil)
        precondition(heading?.numberOfChildren == 1 && heading?.child(at: 0)?.label == "Surviving child"
                     && heading?.child(at: 0)?.destination?.page === survivingPage)

        let split = try await ReaderPDFEditing.exportPages(.split(before: originalIDs[1]), source: movedData, pageIDs: moved)
        guard case .split(let boundary, let earlier, let later) = split else { preconditionFailure("No split copies") }
        let firstOutput = root.appending(path: "Pages 1-2.pdf")
        let secondOutput = root.appending(path: "Pages 3-3.pdf")
        try earlier.write(to: firstOutput)
        try later.write(to: secondOutput)
        guard let opening = PDFDocument(url: firstOutput), let ending = PDFDocument(url: secondOutput),
              let first = opening.page(at: 0), let second = opening.page(at: 1)
        else { preconditionFailure("Could not reopen both split copies") }
        precondition(boundary == 2 && labels(opening) == ["iv", "附A"] && labels(ending) == ["v"])
        let splitLink = first.annotations.first { $0.bounds.minY == 20 }?.destination
        precondition(splitLink?.page === second && splitLink?.point == CGPoint(x: 24, y: 52) && splitLink?.zoom == 1.5)
        precondition(!first.annotations.contains { $0.bounds.minY == 45 })
        precondition(first.annotations.filter { $0.type == "Text" && $0.contents == note.contents }.count == 1)
        precondition(ending.page(at: 0)?.annotations.contains { $0.contents == note.contents } == false)
        precondition(opening.outlineRoot?.child(at: 2)?.label == group.label)
        precondition(ending.outlineRoot?.numberOfChildren == 1)
        precondition(ending.outlineRoot?.child(at: 0)?.child(at: 0)?.destination?.page === ending.page(at: 0))

        let invalidRequests: [ReaderPDFEditing.PageExport] = [.extract([]), .extract([moved[0], "removed"]),
                                                              .split(before: moved[0]), .split(before: "removed")]
        for request in invalidRequests {
            do {
                _ = try await ReaderPDFEditing.exportPages(request, source: movedData, pageIDs: moved)
                preconditionFailure("An invalid PDF export target was accepted")
            } catch ReaderFailure.unsupportedPDFEdit {}
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ReaderPDFEditing.exportPages(.split(before: originalIDs[1]), source: movedData, pageIDs: moved)
        }
        do {
            _ = try await cancelled.value
            preconditionFailure("A cancelled split produced copies")
        } catch is CancellationError {}

        let library = ReaderLibrary(root: root.appending(path: "Library"))
        let book = try await library.importBook(from: host)
        let pages = ReaderPDFAnchor.originalPages(count: 2)
        let edit = try await library.queuePDFEdit(.insert(after: pages[0]), input: host, inserted: source,
                                                  scope: book.generation, expectedParent: nil, pages: pages)
        let saved = try await library.commitPDFEdit(edit)
        let output = try await library.file(for: saved.revision)
        guard let merged = PDFDocument(url: output), let insertPage = merged.page(at: 1),
              let secondCopy = merged.page(at: 2), let thirdCopy = merged.page(at: 3) else {
            preconditionFailure("Could not reopen the revision with inserted pages")
        }
        precondition(labels(merged) == ["1", "iv", "v", "附A", "5"])
        let flattened = try ReaderPDFExportData.representation(of: merged, options: [.burnInAnnotationsOption: true])
        precondition(labels(PDFDocument(data: flattened)!) == labels(merged))
        let originalBytes = try Data(contentsOf: source)
        precondition(originalBytes == makeLinkedPDF())
        print("Authored PDF page labels survived reorder, extraction, insertion, revision and flattened export")
        let explicit = insertPage.annotations.first { $0.bounds.minY == 20 }?.destination
        let implicit = insertPage.annotations.first { $0.bounds.minY == 45 }?.destination
        let website = insertPage.annotations.first { $0.bounds.minY == 70 }?.action as? PDFActionURL
        precondition(saved.selected && merged.pageCount == 5 && explicit?.page === thirdCopy
                     && explicit?.point == CGPoint(x: 24, y: 52) && explicit?.zoom == 1.5)
        precondition(implicit?.page === secondCopy && website?.url?.absoluteString == "https://example.com/")
        print("PDF extraction and split kept retained labels, links, annotations and outline groups and rejected stale selections")
    }

    @MainActor
    private static func checkPDFThumbnailReorder(in root: URL) async throws {
        let display = ["a", "b", "c", "d", "e", "f"]
        precondition(ReaderPDFEditing.orderAfterDrop(in: display, dragged: "b", selected: ["b", "d"], onto: "f")
                     == ["a", "c", "e", "f", "b", "d"])
        precondition(ReaderPDFEditing.orderAfterDrop(in: display, dragged: "d", selected: ["b", "d"], onto: "a")
                     == ["b", "d", "a", "c", "e", "f"])
        precondition(ReaderPDFEditing.orderAfterDrop(in: display, dragged: "f", selected: ["b", "d"], onto: "b")
                     == ["a", "f", "b", "c", "d", "e"])
        precondition(ReaderPDFEditing.orderAfterDrop(in: display, dragged: "b", selected: ["b", "c"], onto: "c") == nil)
        precondition(ReaderPDFEditing.orderAfterDrop(in: display, dragged: "b", selected: ["b", "c"], onto: "a")
                     == ["b", "c", "a", "d", "e", "f"])
        precondition(ReaderPDFEditing.orderAfterDrop(in: display, dragged: "b", selected: ["b", "stale"], onto: "a") == nil)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appending(path: "Original.pdf")
        let original = makeLinkedPDF()
        try original.write(to: input)
        let home = root.appending(path: "Library")
        let library = ReaderLibrary(root: home)
        let book = try await library.importBook(from: input)
        let pages = ReaderPDFAnchor.originalPages(count: 3)
        let selection = Set([pages[0], pages[2]])
        guard let order = ReaderPDFEditing.orderAfterDrop(in: pages, dragged: pages[0], selected: selection, onto: pages[1])
        else { preconditionFailure("The selected thumbnail group did not move") }
        guard let malformed = PDFDocument(data: original) else { preconditionFailure("Cannot read the source PDF") }
        do {
            _ = try ReaderPDFEditing.apply(.reorder([pages[2], pages[2], pages[0]]), document: malformed, pageIDs: pages)
            preconditionFailure("A duplicate page was accepted")
        } catch ReaderFailure.unsupportedPDFEdit {}
        precondition(malformed.page(at: 0)?.label == "iv")

        let mark = ReaderPDFMark(bookID: book.id, pageIndex: 0, pageID: pages[0],
                                 bounds: CGRect(x: 80, y: 100, width: 20, height: 20),
                                 kind: .note, contents: "Keep with the first page")
        try await library.addPDFMarks([mark])
        let bookmark = ReaderBookmark(bookID: book.id, location: .init(pageIndex: 0, pdfPageID: pages[0]), title: "Original page")
        try await library.addBookmark(bookmark)
        let command = ReaderPDFEditing.command(for: .reorder(order)).operation
        let queued = try await library.queuePDFEdit(command, input: input, inserted: nil, scope: book.generation,
                                                    expectedParent: nil, pages: pages)
        let reopened = ReaderLibrary(root: home)
        let pending = try await reopened.pendingPDFEdits(for: book.id)
        guard let recovered = pending.first, recovered.id == queued.id, case .reorder(let recoveredOrder) = recovered.command
        else { preconditionFailure("The page order did not survive reopening the library") }
        precondition(recoveredOrder == order)
        let saved = try await reopened.commitPDFEdit(recovered)
        let output = try await reopened.file(for: saved.revision)
        let source = try await reopened.file(for: book)
        let restored = try await reopened.readingState(for: book.id)
        guard let reordered = PDFDocument(url: output), let first = reordered.page(at: 0),
              let moved = reordered.page(at: 1), let last = reordered.page(at: 2) else {
            preconditionFailure("The reordered PDF could not be read")
        }
        precondition(saved.selected && saved.revision.pages == [pages[1], pages[0], pages[2]])
        precondition([first.label, moved.label, last.label] == ["v", "iv", "附A"])
        precondition(moved.annotations.first { $0.bounds.minY == 45 }?.destination?.page === first)
        precondition(moved.annotations.first { $0.bounds.minY == 20 }?.destination?.page === last)
        precondition(moved.annotations.filter { $0.contents == mark.contents }.count == 1)
        precondition(restored?.bookmarks == [bookmark])
        precondition(ReaderPDFAnchor.index(in: saved.revision.pages, id: bookmark.location.pdfPageID, legacyIndex: 0) == 1)
        let sourceBytes = try Data(contentsOf: source)
        precondition(sourceBytes == original)
        try await reopened.choosePDFRevision(nil, for: book.id, expected: saved.revision.id)
        try await reopened.choosePDFRevision(saved.revision.id, for: book.id, expected: nil)
        print("Thumbnail reorder journal recovered with unchanged original, stable PDF links, labels, annotation and bookmark")
    }

    private static func checkPDFLibraryMerge(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let cover = root.appending(path: "Merge Cover.pdf")
        let linked = root.appending(path: "Merge Chapters.pdf")
        try makePDF(cover, pages: 2)
        try makeLinkedPDF().write(to: linked)
        let library = ReaderLibrary(root: root.appending(path: "Library"))
        let first = try await library.importBook(from: cover)
        let second = try await library.importBook(from: linked)
        let original = try await library.file(for: first)
        let ids = ReaderPDFAnchor.originalPages(count: 2)
        let edit = try await library.queuePDFEdit(.rotate([ids[1]], 90), input: original, inserted: nil,
                                                  scope: first.generation, expectedParent: nil, pages: ids)
        let selected = try await library.commitPDFEdit(edit).revision
        let revision = try await library.file(for: selected)
        let before = try Data(contentsOf: revision)
        let note = ReaderPDFMark(bookID: first.id, pageIndex: 1, pageID: ids[1],
                                 bounds: CGRect(x: 40, y: 90, width: 18, height: 18),
                                 kind: .note, contents: "Saved after selecting the revision")
        try await library.addPDFMarks([note])

        let bytes = try await library.mergePDFs([first.generation, second.generation]) { _ in
            preconditionFailure("Both merge sources are available offline")
        }
        guard let merged = PDFDocument(data: bytes), let notePage = merged.page(at: 1),
              let firstChapter = merged.page(at: 2), let chapterEnd = merged.page(at: 4),
              let outline = merged.outlineRoot else { preconditionFailure("Could not reopen merged PDF") }
        precondition(merged.pageCount == 5 && notePage.rotation == 90)
        precondition(notePage.annotations.filter {
            $0.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "Text" && $0.contents == note.contents
        }.count == 1)
        precondition((0..<merged.pageCount).compactMap { merged.page(at: $0)?.label } == ["1", "2", "iv", "v", "附A"])
        let link = firstChapter.annotations.first { $0.bounds.minY == 20 }?.destination
        precondition(link?.page === chapterEnd && link?.zoom == 1.5 && link?.point == CGPoint(x: 24, y: 52))
        precondition(outline.child(at: 0)?.label == first.title && outline.child(at: 1)?.label == second.title)
        let chapterOutline = outline.child(at: 1)?.child(at: 0)
        precondition(chapterOutline?.label == "Third page" && chapterOutline?.destination?.page === chapterEnd)
        precondition(chapterOutline?.child(at: 0)?.destination?.page === merged.page(at: 3))
        let after = try Data(contentsOf: revision)
        let originalAfter = try Data(contentsOf: try await library.file(for: second))
        precondition(after == before && originalAfter == makeLinkedPDF())

        let remote = root.appending(path: "Remote Revision.pdf")
        try FileManager.default.moveItem(at: revision, to: remote)
        do {
            _ = try await library.mergePDFs([first.generation, second.generation]) { request in
                guard case .pdf(let item) = request, item.id == selected.id else {
                    preconditionFailure("Expected the selected PDF revision to download")
                }
                _ = try await library.installCloudRevision(remote, for: item)
                try await library.choosePDFRevision(nil, for: first.id, expected: selected.id)
            }
            preconditionFailure("A merge finished using a superseded revision")
        } catch ReaderFailure.pdfRevisionChanged {}
    }

    private static func makeLinkedPDF() -> Data {
        makeClassicPDF([
            "<< /Type /Catalog /Pages 2 0 R /Outlines 10 0 R /PageLabels << /Kids [13 0 R 14 0 R] >> >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 /Resources << >> >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 240] /Annots [6 0 R 7 0 R 8 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 210 240] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 220 240] >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 20 60 40] /A << /S /GoTo /D [5 0 R /XYZ 24 52 1.5] >> >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 45 60 65] /Dest [4 0 R /Fit] >>",
            "<< /Type /Annot /Subtype /Link /Rect [20 70 60 90] /A << /S /URI /URI (https://example.com/) >> >>",
            "<< /Title (Third page) /Parent 10 0 R /Dest [5 0 R /FitH 84] /First 11 0 R /Last 11 0 R /Count 1 /Next 12 0 R >>",
            "<< /Type /Outlines /First 9 0 R /Last 12 0 R /Count 3 >>",
            "<< /Title (Surviving child) /Parent 9 0 R /Dest [4 0 R /XYZ 20 80 1] >>",
            "<< /Title (Removed leaf) /Parent 10 0 R /Prev 9 0 R /Dest [5 0 R /Fit] >>",
            "<< /Limits [0 0] /Nums [0 << /S /r /St 4 >>] >>",
            "<< /Limits [2 2] /Nums [2 << /S /A /P <FEFF9644> >>] >>",
        ])
    }

    private static func makeClassicPDF(_ objects: [String]) -> Data {
        var data = Data("%PDF-1.7\n".utf8)
        var offsets: [Int] = []
        for (index, object) in objects.enumerated() {
            offsets.append(data.count)
            data.append(Data("\(index + 1) 0 obj\n\(object)\nendobj\n".utf8))
        }
        let xref = data.count
        let size = offsets.count + 1
        data.append(Data("xref\n0 \(size)\n0000000000 65535 f \n".utf8))
        for offset in offsets { data.append(Data(String(format: "%010d 00000 n \n", offset).utf8)) }
        data.append(Data("trailer\n<< /Size \(size) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8))
        return data
    }

    @MainActor
    private static func checkPDFFormProtection(root: URL) async throws {
        func fixture(catalog: String = "", form: String = "", fieldType: String = "Tx",
                     field: String = "", widget: String = "", extra: [String] = []) -> Data {
            makeClassicPDF([
                "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] \(form) >> \(catalog) >>",
                "<< /Type /Pages /Kids [3 0 R] /Count 1 /Resources << >> >>",
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 240] /Annots [5 0 R] >>",
                "<< /FT /\(fieldType) /T (Response) /Kids [5 0 R] \(field) >>",
                "<< /Type /Annot /Subtype /Widget /Rect [20 20 120 44] /Parent 4 0 R /P 3 0 R \(widget) >>",
            ] + extra)
        }

        let standard = fixture(form: "/XFA null /CO []",
                               widget: "/A << /S /URI /URI (https://example.com/) >>")
        guard let ordinary = PDFDocument(data: standard) else { preconditionFailure("Invalid AcroForm fixture") }
        precondition(ReaderPDFEditing.protection(for: ordinary) == nil)
        precondition(ReaderPDFEditing.configureFormWidgets(in: ordinary, readOnly: false))

        let template = "<template xmlns=\"http://www.xfa.org/schema/xfa-template/2.8/\"/>"
        let cases: [(Data, ReaderPDFEditing.Protection)] = [
            (fixture(form: "/XFA [(template) 6 0 R]",
                     extra: ["<< /Length \(template.utf8.count) >>\nstream\n\(template)\nendstream"]), .dynamicForm),
            (fixture(form: "/CO [4 0 R]"), .scriptedForm),
            (fixture(field: "/AA << /C << /S /JavaScript /JS () >> >>"), .scriptedForm),
            (fixture(widget: "/A << /S /Named /N /NextPage /Next [<< /S /SubmitForm /F () >>] >>"), .scriptedForm),
            (fixture(catalog: "/OpenAction << /S /JavaScript /JS () >>"), .scriptedForm),
            (fixture(catalog: "/Names << /JavaScript << /Names [(initialize) << /S /JavaScript /JS () >>] >> >>"),
             .scriptedForm),
            (fixture(catalog: "/Perms << >>"), .signature),
            (fixture(fieldType: "Sig"), .signature),
        ]

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = ReaderLibrary(root: root.appending(path: "Library"))
        for (index, test) in cases.enumerated() {
            let (bytes, expected) = test
            let url = root.appending(path: "Protected-\(index).pdf")
            try bytes.write(to: url)
            let book = try await library.importBook(from: url)
            let original = try await library.file(for: book)
            let originalBytes = try Data(contentsOf: original)
            precondition(originalBytes == bytes)
            guard let document = PDFDocument(url: original) else { preconditionFailure("Invalid protected fixture") }
            precondition(ReaderPDFEditing.protection(for: document) == expected, "Protection case \(index)")
            precondition(!ReaderPDFEditing.configureFormWidgets(in: document, readOnly: true))
            if expected != .signature {
                precondition(document.page(at: 0)?.annotations.first?.isReadOnly == true)
            }
            let pages = ReaderPDFAnchor.originalPages(count: document.pageCount)
            do {
                _ = try await library.queuePDFEdit(.saveForm, input: original, inserted: nil, scope: book.generation,
                                                   expectedParent: nil, pages: pages)
                preconditionFailure("Protected PDF was accepted for rewriting")
            } catch ReaderFailure.unsupportedPDFEdit {}
            let pending = try await library.pendingPDFEdits(for: book.id)
            precondition(pending.isEmpty)
        }
    }

    private static func checkFormTree(_ data: Data, expectedWidgets: Int) {
        let provider = CGDataProvider(data: data as CFData)!
        let document = CGPDFDocument(provider)!
        withExtendedLifetime(document) {
            var form: CGPDFDictionaryRef?
            let hasForm = CGPDFDictionaryGetDictionary(document.catalog!, "AcroForm", &form)
            var treeWidgets = Set<CGPDFDictionaryRef>()
            func collect(_ fields: CGPDFArrayRef) {
                for position in 0..<CGPDFArrayGetCount(fields) {
                    var field: CGPDFDictionaryRef?
                    precondition(CGPDFArrayGetDictionary(fields, position, &field))
                    var subtype: UnsafePointer<CChar>?
                    if CGPDFDictionaryGetName(field!, "Subtype", &subtype), String(cString: subtype!) == "Widget" {
                        precondition(treeWidgets.insert(field!).inserted)
                    }
                    var children: CGPDFArrayRef?
                    if CGPDFDictionaryGetArray(field!, "Kids", &children) { collect(children!) }
                }
            }
            if expectedWidgets == 0 { precondition(!hasForm) }
            else {
                var roots: CGPDFArrayRef?
                precondition(hasForm && CGPDFDictionaryGetArray(form!, "Fields", &roots))
                collect(roots!)
            }
            var pageWidgets = Set<CGPDFDictionaryRef>()
            for index in 1...document.numberOfPages {
                var annotations: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(document.page(at: index)!.dictionary!, "Annots", &annotations) {
                    for position in 0..<CGPDFArrayGetCount(annotations!) {
                        var item: CGPDFDictionaryRef?
                        var subtype: UnsafePointer<CChar>?
                        if CGPDFArrayGetDictionary(annotations!, position, &item),
                           CGPDFDictionaryGetName(item!, "Subtype", &subtype), String(cString: subtype!) == "Widget" {
                            precondition(pageWidgets.insert(item!).inserted)
                        }
                    }
                }
            }
            precondition(treeWidgets == pageWidgets && pageWidgets.count == expectedWidgets,
                         "The field tree and pages refer to different PDF widget objects")
        }
    }

    @MainActor
    private static func checkPDFButtonRoundTrip(root: URL) async throws {
        func stream(_ content: String, resources: String = "<< >>") -> String {
            "<< /Type /XObject /Subtype /Form /BBox [0 0 24 24] /Resources \(resources) /Length \(content.utf8.count) >>"
                + "\nstream\n\(content)\nendstream"
        }
        let textOnly = makeClassicPDF([
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 240] /Annots [4 0 R] >>",
            "<< /Type /Annot /Subtype /Widget /FT /Tx /T (Observer) /V (Before) /Rect [10 20 120 40] /P 3 0 R >>",
        ])
        let textDocument = PDFDocument(data: textOnly)!
        textDocument.page(at: 0)!.annotations[0].widgetStringValue = "After"
        let textCopy = try ReaderPDFExportData.representation(of: textDocument)
        checkFormTree(textCopy, expectedWidgets: 1)
        precondition(PDFDocument(data: textCopy)?.page(at: 0)?.annotations.first?.widgetStringValue == "After")
        let joinedText = PDFDocument(data: textCopy)!
        let incomingText = try ReaderPDFExportData.isolatingForms(in: PDFDocument(data: textOnly)!, from: joinedText)
        let textFields = ReaderPDFInsertedFields(document: incomingText, startingAt: 1)
        _ = try ReaderPDFEditing.apply(.insert(incomingText, after: "text"), document: joinedText, pageIDs: ["text"])
        let joinedBytes = try withExtendedLifetime(incomingText) {
            try ReaderPDFExportData.representation(of: joinedText, insertedFields: textFields)
        }
        checkFormTree(joinedBytes, expectedWidgets: 2)
        let joined = PDFDocument(data: joinedBytes)!
        let observer = joined.page(at: 0)!.annotations[0]
        let importedObserver = joined.page(at: 1)!.annotations[0]
        precondition(observer.fieldName == "Observer" && observer.widgetStringValue == "After")
        precondition(importedObserver.fieldName == "Imported Form Observer" && importedObserver.widgetStringValue == "Before")
        importedObserver.widgetStringValue = "Changed independently"
        precondition(observer.widgetStringValue == "After")
        let source = makeClassicPDF([
            "<< /Type /Catalog /Pages 2 0 R /PageLabels << /Nums [0 << /P (App.) >>] >> /AcroForm << /Fields [5 0 R 6 0 R] >> >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /Resources << >> >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 240] /Annots [5 0 R 7 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 240] /Annots [8 0 R] >>",
            """
            << /Subtype /Widget /FT /Btn /T (Consent) /V /Off /AS /Off /Rect [20 60 44 84]
              /P 3 0 R /F 4 /AP << /N << /Off 9 0 R /Accepted 10 0 R >> >> >>
            """,
            "<< /FT /Btn /Ff 32768 /T (Route) /V /First /Kids [7 0 R 8 0 R] >>",
            """
            << /Subtype /Widget /Parent 6 0 R /AS /First /Rect [20 20 44 44]
              /P 3 0 R /F 4 /AP << /N << /Off 9 0 R /First 11 0 R >> >> >>
            """,
            """
            << /Subtype /Widget /Parent 6 0 R /AS /Off /Rect [20 20 44 44]
              /P 4 0 R /F 4 /AP << /N << /Off 9 0 R /Second 11 0 R >> >> >>
            """,
            stream("0 0 0 RG 1 1 22 22 re S"),
            stream("0 0 0 RG 1 1 22 22 re S /Mark Do", resources: "<< /XObject << /Mark 12 0 R >> >>"),
            stream("0 0 0 RG 1 1 22 22 re S 0 0 0 rg 7 7 10 10 re f"),
            stream("2 w 4 12 m 10 6 l 20 20 l S"),
        ])
        func buttons(in document: PDFDocument) -> [PDFAnnotation] {
            (0..<document.pageCount).flatMap { document.page(at: $0)?.annotations ?? [] }
                .filter { $0.widgetFieldType == .button }
        }
        func verify(_ document: PDFDocument, selected: [PDFWidgetCellState], route: String) {
            let fields = buttons(in: document)
            precondition((0..<document.pageCount).allSatisfy { document.page(at: $0)?.label == "App." })
            precondition(fields.map(\.buttonWidgetStateString) == ["Accepted", "First", "Second"])
            precondition(fields.map(\.buttonWidgetState) == selected)
            precondition(fields.dropFirst().allSatisfy { $0.widgetStringValue == route })
        }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let input = root.appending(path: "Original.pdf")
        try source.write(to: input)
        let library = ReaderLibrary(root: root.appending(path: "Library"))
        let book = try await library.importBook(from: input)
        let original = try await library.file(for: book)
        guard let document = PDFDocument(url: original) else { preconditionFailure("Could not open button fixture") }
        verify(document, selected: [.offState, .onState, .offState], route: "First")
        let fields = buttons(in: document)
        fields[0].buttonWidgetState = .onState
        fields[1].buttonWidgetState = .offState
        fields[2].buttonWidgetState = .onState
        let pages = ReaderPDFAnchor.originalPages(count: document.pageCount)
        let edited = root.appending(path: "Form Snapshot.pdf")
        try ReaderPDFAnnotations.writeSnapshot(document, to: edited, pages: pages, manifest: [], formSource: original)
        let edit = try await library.queuePDFEdit(.saveForm, input: edited, inserted: nil, scope: book.generation,
                                                  expectedParent: nil, pages: pages)
        let revision = try await library.commitPDFEdit(edit).revision
        let revisionURL = try await library.file(for: revision)
        try checkFormTree(Data(contentsOf: revisionURL), expectedWidgets: 3)
        guard let saved = PDFDocument(url: revisionURL) else { preconditionFailure("Could not reopen saved form") }
        verify(saved, selected: [.onState, .offState, .onState], route: "Second")

        // Export again from the same live PDFKit document after its first serialization.
        fields[0].buttonWidgetState = .offState
        fields[2].buttonWidgetState = .offState
        fields[1].buttonWidgetState = .onState
        let copy = try ReaderPDFExportData.representation(of: document, formSource: original)
        checkFormTree(copy, expectedWidgets: 3)
        let flat = try ReaderPDFExportData.representation(of: document, options: [.burnInAnnotationsOption: true])
        checkFormTree(flat, expectedWidgets: 0)
        guard let reopened = PDFDocument(data: copy) else { preconditionFailure("Could not reopen exported form") }
        verify(reopened, selected: [.offState, .onState, .offState], route: "First")

        let reorder = try await library.queuePDFEdit(.move([pages[1]], .earlier), input: revisionURL, inserted: nil,
                                                     scope: book.generation, expectedParent: revision.id, pages: pages)
        let reordered = try await library.commitPDFEdit(reorder).revision
        let reorderedURL = try await library.file(for: reordered)
        try checkFormTree(Data(contentsOf: reorderedURL), expectedWidgets: 3)
        guard let reorderedForm = PDFDocument(url: reorderedURL) else { preconditionFailure("Could not reopen reordered form") }
        precondition(reordered.pages == Array(pages.reversed()))
        let reorderedFields = buttons(in: reorderedForm)
        precondition(reorderedFields.map(\.buttonWidgetStateString) == ["Second", "Accepted", "First"])
        precondition(reorderedFields.map(\.buttonWidgetState) == [.onState, .onState, .offState])
        precondition(reorderedFields.first?.widgetStringValue == "Second")
        let savedBytes = try Data(contentsOf: revisionURL)
        let split = try await ReaderPDFEditing.exportPages(.split(before: pages[1]), source: savedBytes, pageIDs: pages)
        guard case .split(1, let extractedBytes, let secondPart) = split, let extractedForm = PDFDocument(data: extractedBytes),
              let secondForm = PDFDocument(data: secondPart) else { preconditionFailure("Could not reopen split forms") }
        let extractedButtons = buttons(in: extractedForm)
        checkFormTree(extractedBytes, expectedWidgets: 2)
        checkFormTree(secondPart, expectedWidgets: 1)
        precondition(extractedButtons.first?.buttonWidgetState == .onState)
        precondition(extractedButtons.last?.buttonWidgetState == .offState)
        precondition(extractedButtons.last?.widgetStringValue == "Off",
                     "Extracting the other page must clear a radio choice whose widget was removed")
        let secondButtons = buttons(in: secondForm)
        precondition(secondButtons.count == 1 && secondButtons.first?.buttonWidgetState == .onState
                     && secondButtons.first?.widgetStringValue == "Second")

        let insertion = try await library.queuePDFEdit(.insert(after: reordered.pages.last!), input: reorderedURL,
                                                        inserted: original, scope: book.generation,
                                                        expectedParent: reordered.id, pages: reordered.pages)
        let merged = try await library.commitPDFEdit(insertion).revision
        let mergedURL = try await library.file(for: merged)
        let mergedBytes = try Data(contentsOf: mergedURL)
        checkFormTree(mergedBytes, expectedWidgets: 6)
        let mergedForm = PDFDocument(data: mergedBytes)!
        let mergedFields = buttons(in: mergedForm)
        let insertedRadio = mergedFields.filter { $0.fieldName == "Imported Form Route" }
        let residentRadio = mergedFields.filter { $0.fieldName == "Route" }
        precondition(residentRadio.count == 2 && residentRadio.allSatisfy { $0.widgetStringValue == "Second" })
        precondition(insertedRadio.count == 2 && insertedRadio.allSatisfy { $0.widgetStringValue == "First" })
        precondition(residentRadio.map(\.buttonWidgetState) == [.onState, .offState])
        precondition(insertedRadio.map(\.buttonWidgetState) == [.onState, .offState])
        let checkboxes = mergedFields.filter { $0.widgetControlType == .checkBoxControl }
        precondition(checkboxes.map(\.fieldName) == ["Consent", "Imported Form Consent"])
        precondition(checkboxes.map(\.buttonWidgetState) == [.onState, .offState])

        insertedRadio[0].buttonWidgetState = .offState
        insertedRadio[1].buttonWidgetState = .onState
        let editedCopy = try ReaderPDFExportData.representation(of: mergedForm, formSource: mergedURL)
        checkFormTree(editedCopy, expectedWidgets: 6)
        let independent = buttons(in: PDFDocument(data: editedCopy)!)
        precondition(independent.filter { $0.fieldName == "Route" }.map(\.buttonWidgetState) == [.onState, .offState])
        precondition(independent.filter { $0.fieldName == "Imported Form Route" }.map(\.buttonWidgetState) == [.offState, .onState])
        precondition(independent.filter { $0.widgetControlType == .checkBoxControl }.map(\.buttonWidgetState) == [.onState, .offState])

        let blank = PDFDocument(data: textOnly)!
        blank.page(at: 0)!.removeAnnotation(blank.page(at: 0)!.annotations[0])
        let blankIDs = ReaderPDFAnchor.originalPages(count: 1)
        let sourceForm = PDFDocument(data: source)!
        let insertedFields = ReaderPDFInsertedFields(document: sourceForm, startingAt: 1)
        _ = try ReaderPDFEditing.apply(.insert(sourceForm, after: blankIDs[0]), document: blank, pageIDs: blankIDs)
        let firstForm = try withExtendedLifetime(sourceForm) {
            try ReaderPDFExportData.representation(of: blank, insertedFields: insertedFields)
        }
        checkFormTree(firstForm, expectedWidgets: 3)
        let addedFields = buttons(in: PDFDocument(data: firstForm)!)
        precondition(addedFields.map(\.fieldName) == ["Consent", "Route", "Route"])
        precondition(addedFields.map(\.buttonWidgetState) == [.offState, .onState, .offState])
        print("Inserted PDF forms kept independent checkbox and radio groups across reopen and export")

        let assembled = try ReaderPDFEditing.mergePreparedCopies([
            (title: "Completed form", document: PDFDocument(url: reorderedURL)!),
            (title: "Unfilled form", document: PDFDocument(data: source)!),
            (title: "Text field", document: PDFDocument(data: textCopy)!),
        ])
        checkFormTree(assembled, expectedWidgets: 7)
        let joinedForms = PDFDocument(data: assembled)!
        let joinedButtons = buttons(in: joinedForms)
        precondition(joinedButtons.filter { $0.fieldName == "Route" }.allSatisfy { $0.widgetStringValue == "Second" })
        precondition(joinedButtons.filter { $0.fieldName == "Imported Form Route" }.allSatisfy { $0.widgetStringValue == "First" })
        precondition(joinedButtons.filter { $0.widgetControlType == .checkBoxControl }.map(\.buttonWidgetState) == [.onState, .offState])
        precondition(joinedForms.page(at: 4)?.annotations.first?.widgetStringValue == "After")

        let finalOriginal = try Data(contentsOf: original)
        precondition(finalOriginal == source)
    }

    private static func checkMixedPDFRecognition(root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "Mixed.pdf")

        func line(_ text: String, size: CGFloat = 24) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, size, nil),
                .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ]))
        }

        func image(_ text: String) -> CGImage {
            let glyphs = line(text, size: 48)
            let width = Int(ceil(CTLineGetTypographicBounds(glyphs, nil, nil, nil))) + 4
            let bitmap = CGContext(data: nil, width: width, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(CGRect(x: 0, y: 0, width: width, height: 64))
            bitmap.textPosition = CGPoint(x: 1, y: 18)
            CTLineDraw(glyphs, bitmap)
            return bitmap.makeImage()!
        }

        var box = CGRect(x: 0, y: 0, width: 560, height: 270)
        let pdf = CGContext(source as CFURL, mediaBox: &box, nil)!
        func drawScan(_ value: String, at x: CGFloat, baseline y: CGFloat) {
            let bitmap = image(value)
            pdf.draw(bitmap, in: CGRect(x: x, y: y - 9, width: CGFloat(bitmap.width) / 2, height: 32))
        }
        func drawMixed(_ native: String, _ scan: String, y: CGFloat) {
            let glyphs = line(native)
            pdf.textPosition = CGPoint(x: 32, y: y)
            CTLineDraw(glyphs, pdf)
            drawScan(scan, at: 39 + CTLineGetTypographicBounds(glyphs, nil, nil, nil), baseline: y)
        }
        pdf.beginPDFPage(nil)
        drawMixed("HARBOR CONTROL NOTICE", "RAVEN", y: 207)
        drawMixed("PORT", "MARINERS MUST REPORT", y: 141)
        drawScan("OUTSIDE REGION", at: 32, baseline: 59)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        drawScan("UNSELECTED PAGE", at: 32, baseline: 207)
        pdf.endPDFPage()
        pdf.beginPDFPage(nil)
        drawMixed("RAVEN", "RAVEN", y: 207)
        let port = line("PORT")
        pdf.textPosition = CGPoint(x: 32, y: 141)
        CTLineDraw(port, pdf)
        let scanOrigin = 39 + CTLineGetTypographicBounds(port, nil, nil, nil)
        drawScan("TIDAL", at: scanOrigin, baseline: 141)
        pdf.textPosition = CGPoint(x: scanOrigin + CGFloat(image("TIDAL").width) / 2 + 9, y: 141)
        CTLineDraw(line("STARBOARD"), pdf)
        pdf.endPDFPage()
        pdf.closePDF()

        let original = try Data(contentsOf: source)
        let pageID = "mixed-0"
        let whole = ReaderPDFRecognitionTarget(pageID: pageID, index: 0, region: nil)
        let top = ReaderPDFRecognitionTarget(pageID: pageID, index: 0, region: CGRect(x: 22, y: 190, width: 520, height: 47))
        let profile = ReaderPDFRecognition.profile(for: ["en-US"])
        let lines = try ReaderPDFRecognition.recognize(source: source, target: whole, profile: profile)
        let scoped = try ReaderPDFRecognition.recognize(source: source, target: top, profile: profile)
        let other = ReaderPDFRecognitionTarget(pageID: "mixed-2", index: 2, region: nil)
        let adjacent = try ReaderPDFRecognition.recognize(source: source, target: other, profile: profile)
        precondition(adjacent.map(\.text) == ["RAVEN", "TIDAL"])
        precondition(adjacent[0].bounds.minX > 110 && adjacent[1].bounds.minX > 90)
        precondition(lines.map(\.text) == ["RAVEN", "MARINERS MUST REPORT", "OUTSIDE REGION"], "\(lines.map(\.text))")
        precondition(scoped.map(\.text) == ["RAVEN"], "\(scoped.map(\.text))")
        let first = scoped[0]
        precondition(first.bounds.minX > 350 && top.region!.contains(first.bounds))
        precondition(first.glyphs?.map(\.range) == (0..<5).map { $0..<($0 + 1) })
        precondition(first.baseline.map { $0.start.x > 350 && $0.end.x > $0.start.x } == true)

        let output = try ReaderPDFTextLayer.write(into: original, lines: [0: scoped])
        let searchable = PDFDocument(data: output)!
        let text = searchable.page(at: 0)!.string ?? ""
        precondition(text.contains("RAVEN") && text.components(separatedBy: "HARBOR CONTROL NOTICE").count == 2)
        precondition(!text.contains("MARINERS") && !text.contains("OUTSIDE"))
        precondition(searchable.pageCount == 3 && searchable.page(at: 1)?.numberOfCharacters == 0)
        precondition(searchable.page(at: 2)?.string?.contains("TIDAL") == false && output.starts(with: original))
        let firstPage = searchable.page(at: 0)!
        let recognition = searchable.findString("RAVEN", withOptions: []).filter { $0.pages.contains(firstPage) }
        precondition(recognition.count == 1)
        precondition(recognition[0].bounds(for: firstPage).intersects(first.bounds))
        let untouched = try Data(contentsOf: source)
        precondition(untouched == original)

        let libraryURL = root.appending(path: "Library")
        let library = ReaderLibrary(root: libraryURL)
        let book = try await library.importBook(from: source)
        let previous = profile.previous!
        let oldKey = ReaderPDFRecognitionCacheKey(fingerprint: book.id, target: whole, profile: previous)
        let newKey = ReaderPDFRecognitionCacheKey(fingerprint: book.id, target: whole, profile: profile)
        let outside = lines[2]
        let superseded = ReaderPDFRecognizedLine(pageID: pageID, text: "PORT MARINERS MUST REPORT", bounds: lines[1].bounds)
        _ = try await library.savePDFRecognitionResult([outside, superseded], key: oldKey, for: book.generation)
        let beforeRefresh = try await library.pdfRecognitionForSummary(book.id, profile: profile)
        precondition(beforeRefresh.pages[pageID] == [outside, superseded] && beforeRefresh.completed.isEmpty)
        let staleHit = try await library.cachedPDFRecognitionResult(newKey, for: book.generation)
        precondition(staleHit == nil)
        let captured = try ReaderPDFRecognition.recognize(source: source, target: whole, profile: profile)
        let updated = try await library.savePDFRecognitionResult(captured, key: newKey, for: book.generation)
        precondition(updated.map(\.text) == lines.map(\.text) && updated.last?.id == outside.id)
        let reopened = ReaderLibrary(root: libraryURL)
        let afterRefresh = try await reopened.pdfRecognitionForSummary(book.id, profile: profile)
        precondition(afterRefresh.pages[pageID] == updated && afterRefresh.completed == [pageID])
        print("Vision OCR preserved inline scanned words and regional export without duplicating native PDF text; older cache refreshed safely")
    }

    private static func checkSearchablePDF(_ source: URL) throws {
        guard let pdf = PDFDocument(url: source), let first = pdf.page(at: 0) else {
            preconditionFailure("OCR fixture could not be reopened")
        }
        let note = PDFAnnotation(bounds: CGRect(x: 145, y: 155, width: 12, height: 12),
                                 forType: .text, withProperties: nil)
        note.contents = "Existing note"
        first.addAnnotation(note)
        let link = PDFAnnotation(bounds: CGRect(x: 52, y: 130, width: 44, height: 12),
                                 forType: .link, withProperties: nil)
        link.action = PDFActionURL(url: URL(string: "https://example.com/reader")!)
        first.addAnnotation(link)
        let field = PDFAnnotation(bounds: CGRect(x: 20, y: 190, width: 130, height: 24),
                                  forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "ExistingField"
        field.widgetStringValue = "Existing form value"
        first.addAnnotation(field)
        guard let input = pdf.dataRepresentation() else { preconditionFailure("Could not stage OCR fixture") }
        let line = ReaderPDFRecognizedLine(pageID: "original-0", text: "Scan Anchor 中文",
                                           bounds: CGRect(x: 31, y: 80, width: 130, height: 14))
        let result = try ReaderPDFTextLayer.write(into: input, lines: [0: [line]])
        precondition(result.starts(with: input))
        guard let reopened = PDFDocument(data: result), let target = reopened.page(at: 0) else {
            preconditionFailure("Could not reopen OCR export")
        }
        precondition(reopened.pageCount == pdf.pageCount)
        precondition(target.string?.contains(line.text) == true, "OCR export lost Unicode text")
        precondition(reopened.page(at: 1)?.string?.contains(line.text) != true)
        precondition(target.annotations.contains { $0.contents == note.contents })
        precondition(target.annotations.compactMap { $0.action as? PDFActionURL }.first?.url ==
            (link.action as? PDFActionURL)?.url)
        precondition(target.annotations.first { $0.fieldName == field.fieldName }?.widgetStringValue ==
            field.widgetStringValue)
    }

    private static func checkSynchronizedReadingPositions(root: URL, source: URL) async throws {
        let macRoot = root.appending(path: "Mac")
        let mac = ReaderLibrary(root: macRoot)
        let ipad = ReaderLibrary(root: root.appending(path: "iPad"))
        let book = try await mac.importBook(from: source)
        func publish(_ sender: ReaderLibrary, to peer: ReaderLibrary, sequence: UInt8) async throws -> ReaderPendingChange {
            let changes = try await sender.pendingCloudChanges()
            guard let record = changes.first(where: { $0.kind == .book && $0.id == book.id }) else {
                preconditionFailure("Missing pending reading position")
            }
            let fields = Data([sequence])
            _ = try await sender.prepareCloudUpload(for: record)
            _ = try await peer.applyCloudCatalogPage([.init(change: record, systemFields: fields)],
                                                     account: "reader", checkpoint: fields)
            try await sender.acknowledgeCloudChange(record, systemFields: fields)
            return record
        }

        let start = try await mac.savePosition(.init(pageIndex: 0), for: book.id, reachedEnd: false)!
        _ = try await publish(mac, to: ipad, sequence: 1)
        _ = try await ipad.installCloudFile(source, for: book)
        let macReopened = ReaderLibrary(root: macRoot)
        let earlier = try await macReopened.savePosition(.init(pageIndex: 1), for: book.id, reachedEnd: false)!
        precondition(earlier.revision!.version.deviceID == start.revision!.version.deviceID)
        precondition(earlier.revision!.version.sequence > start.revision!.version.sequence)
        _ = try await publish(macReopened, to: ipad, sequence: 2)

        // The iPad received Mac's update while its open reader still displayed the initial page.
        let local = try await ipad.savePosition(.init(pageIndex: 2), for: book.id, reachedEnd: false,
                                               from: .init(current: start))!
        precondition(local.revision!.basedOn == start.revision!.version)
        let iPadBook = try await ipad.snapshot().books.first!
        precondition(Set(iPadBook.readingPositions.compactMap { $0.location.pageIndex }) == [1, 2])
        let conflict = try await publish(ipad, to: macReopened, sequence: 3)
        let macBook = try await macReopened.snapshot().books.first!
        precondition(macBook.readingPositions == iPadBook.readingPositions)

        // Continue one branch without discarding its sibling, then explicitly choose the other.
        let next = try await ipad.savePosition(.init(pageIndex: 3), for: book.id, reachedEnd: false,
                                              from: .init(current: local))!
        let continued = try await ipad.snapshot().books.first!
        precondition(Set(continued.readingPositions.compactMap { $0.location.pageIndex }) == [1, 3])
        let chosen = try await ipad.savePosition(earlier.location, for: book.id, reachedEnd: false,
                                                from: .init(current: earlier, resolving: next))!
        precondition(chosen.revision?.basedOn == earlier.revision?.version)
        _ = try await publish(ipad, to: macReopened, sequence: 4)
        let resolved = try await macReopened.snapshot().books.first!
        precondition(resolved.readingPositions == [chosen])

        // A different delivery of the old conflict must not recreate the dismissed positions.
        let delayed = ReaderPendingChange(kind: conflict.kind, id: conflict.id, version: "delayed", payload: conflict.payload)
        _ = try await macReopened.applyCloudCatalogPage([.init(change: delayed, systemFields: Data([5]))],
                                                        account: "reader", checkpoint: Data([5]))
        let afterReplay = try await macReopened.snapshot().books.first!
        precondition(afterReplay.readingPositions == [chosen])

        // A legacy metadata edit can omit the revision while retaining the reading position.
        var legacy = resolved
        legacy.title = "Changed by older reader"
        legacy.positionRevision = nil
        _ = try await ipad.applyCloudCatalogPage([remote(legacy, kind: .book, id: book.id, version: "legacy-title")],
                                                 account: "reader", checkpoint: Data([6]))
        let afterLegacyEdit = try await ipad.snapshot().books.first!
        precondition(afterLegacyEdit.title == legacy.title && afterLegacyEdit.readingPositions == [chosen])

        // Both devices can read away from the same anchor while offline.
        let macOffline = try await macReopened.savePosition(.init(pageIndex: 4), for: book.id, reachedEnd: false,
                                                           from: .init(current: chosen))!
        let ipadOffline = try await ipad.savePosition(.init(pageIndex: 5), for: book.id, reachedEnd: false,
                                                      from: .init(current: chosen))!
        _ = try await publish(macReopened, to: ipad, sequence: 7)
        let iPadConflict = try await ipad.snapshot().books.first!
        precondition(Set(iPadConflict.readingPositions.compactMap { $0.revision?.version.sequence }) ==
                     [macOffline.revision!.version.sequence, ipadOffline.revision!.version.sequence])
        precondition(Set(iPadConflict.readingPositions.compactMap { $0.location.pageIndex }) == [4, 5])
        _ = try await publish(ipad, to: macReopened, sequence: 8)
        let reunited = try await macReopened.snapshot().books.first!
        precondition(reunited.readingPositions == iPadConflict.readingPositions)

        // The viewport can still hold an earlier basis when the intermediate turn commits.
        // Turning back to that exact anchor must create a new event on the iPad branch.
        let staleBasis = ReaderPositionBasis(current: ipadOffline)
        let intermediate = try await ipad.savePosition(.init(pageIndex: 6), for: book.id, reachedEnd: false,
                                                       from: staleBasis)!
        let returned = try await ipad.savePosition(ipadOffline.location, for: book.id, reachedEnd: false,
                                                   from: staleBasis)!
        precondition(returned.revision!.version.sequence > intermediate.revision!.version.sequence)
        let updated = try await ipad.snapshot().books.first!
        precondition(updated.readingPositions.count == 2 && updated.readingPositions.contains(returned)
                     && updated.readingPositions.contains(macOffline))
        _ = try await publish(ipad, to: macReopened, sequence: 9)
        let reopenedPeer = try await ReaderLibrary(root: macRoot).snapshot().books.first!
        precondition(reopenedPeer.readingPositions == updated.readingPositions)
        print("Rapid page turns preserved the final position and its independent cloud sibling")
    }

    private static func checkCloudMerge(_ url: URL, book: ReaderBook, other: ReaderBook,
                                        collection: ReaderCollection) throws {
        let database = try ReaderDatabase(url: url)
        let mark = ReaderPDFMark(bookID: book.id, pageIndex: 0, bounds: CGRect(x: 10, y: 10, width: 10, height: 10),
                                 kind: .note, contents: "Original")
        let entry = ReaderCollectionEntry(collectionID: collection.id, bookID: other.id, order: 1)
        let initial = [
            try remote(book, kind: .book, id: book.id, version: "base-book"),
            try remote(mark, kind: .pdfMark, id: mark.id, version: "base-note"),
            try remote(entry, kind: .membership, id: entry.id, version: "base-member"),
        ]
        try database.stageRemote(initial)
        let beforeCheckpoint = try database.read(.book, as: ReaderBook.self)
        precondition(beforeCheckpoint.isEmpty)
        let reopened = try ReaderDatabase(url: url)
        let advanced = try reopened.advanceCloudCheckpoint(account: "owner", checkpoint: Data([1]))
        precondition(advanced)

        var localBook = book
        localBook.title = "Local title"
        localBook.location = ReaderLocation(pageIndex: 1)
        var localMark = mark
        localMark.contents = "Local note"
        var remoteBook = book
        remoteBook.author = "Remote author"
        remoteBook.location = ReaderLocation(pageIndex: 2)
        var remoteMark = mark
        remoteMark.contents = "Remote note"
        var movedEntry = entry
        movedEntry.order = 20
        try reopened.transaction {
            try reopened.save(localBook, kind: .book, id: book.id)
            try reopened.save(localMark, kind: .pdfMark, id: mark.id)
            try reopened.remove(.membership, id: entry.id)
        }
        let incoming = [
            try remote(remoteBook, kind: .book, id: book.id, version: "remote-book"),
            try remote(remoteMark, kind: .pdfMark, id: mark.id, version: "remote-note"),
            try remote(movedEntry, kind: .membership, id: entry.id, version: "remote-order"),
        ]
        try reopened.stageRemote(incoming)
        _ = try reopened.advanceCloudCheckpoint(account: "owner", checkpoint: Data([2]))
        try reopened.stageRemote(incoming)
        _ = try reopened.advanceCloudCheckpoint(account: "owner", checkpoint: Data([3]))
        let books = try reopened.read(.book, as: ReaderBook.self)
        let notes = try reopened.read(.pdfMark, as: ReaderPDFMark.self)
        let members = try reopened.read(.membership, as: ReaderCollectionEntry.self)
        precondition(books.first?.title == localBook.title && books.first?.author == remoteBook.author)
        let pages = [books.first?.location?.pageIndex, books.first?.alternateLocation?.pageIndex]
        precondition(Set(pages.compactMap { $0 }) == [1, 2])
        precondition(notes.count == 2 && Set(notes.map(\.contents)) == ["Local note", "Remote note"])
        precondition(members.isEmpty)
        let membershipChanges = try reopened.pendingChanges(limit: 20).filter { $0.kind == .membership }
        precondition(membershipChanges.count == 1 && membershipChanges.first?.payload == nil)
    }

    private static func checkEbookMarkConflicts(_ root: URL) async throws {
        let file = try makeEPUB(in: root, name: "Concurrent Highlights")
        let mac = ReaderLibrary(root: root.appending(path: "Mac"))
        let ipad = ReaderLibrary(root: root.appending(path: "iPad"))
        let book = try await mac.importBook(from: file)
        let anchor = ReaderLocation(selector: "epubcfi(/6/2!/4/2:4)", resource: "chapter.xhtml",
                                    publicationRevision: book.id, quote: "Concurrent highlight")
        let mark = ReaderTextMark(bookID: book.id, location: anchor, color: .yellow, note: "Original note")
        try await mac.saveTextMark(mark)

        func acceptOnServer(_ change: ReaderPendingChange, from library: ReaderLibrary, tag: UInt8) async throws
            -> ReaderRemoteRecord {
            let systemFields = Data([tag])
            let upload = try await library.prepareCloudUpload(for: change)
            precondition(upload != nil)
            try await library.acknowledgeCloudChange(change, systemFields: systemFields)
            return ReaderRemoteRecord(change: change, systemFields: systemFields)
        }

        func pendingMark(_ library: ReaderLibrary, id: String) async throws -> ReaderPendingChange {
            let pending = try await library.pendingCloudChanges()
            guard let change = pending.first(where: { $0.kind == .textMark && $0.id == id }) else {
                preconditionFailure("Missing text mark change")
            }
            return change
        }

        var initial: [ReaderRemoteRecord] = []
        for change in try await mac.pendingCloudChanges() {
            initial.append(try await acceptOnServer(change, from: mac, tag: 1))
        }
        _ = try await ipad.applyCloudCatalogPage(initial, account: "marks", checkpoint: Data([1]))

        try await ipad.updateTextMark(mark.id, in: book.generation, note: "New text from iPad")
        let renamed = try await acceptOnServer(pendingMark(ipad, id: mark.id), from: ipad, tag: 2)
        _ = try await mac.applyCloudCatalogPage([renamed], account: "marks", checkpoint: Data([2]))
        try await mac.updateTextMark(mark.id, in: book.generation, color: .pink)
        let colorOnly = try await mac.textMarks(for: book.generation)
        precondition(colorOnly.count == 1 && colorOnly[0].note == "New text from iPad" && colorOnly[0].color == .pink)
        let colored = try await acceptOnServer(pendingMark(mac, id: mark.id), from: mac, tag: 3)
        _ = try await ipad.applyCloudCatalogPage([colored], account: "marks", checkpoint: Data([3]))
        try await ipad.updateTextMark(mark.id, in: book.generation, note: "New text from iPad")
        let unchanged = try await ipad.pendingCloudChanges()
        precondition(unchanged.isEmpty)

        try await mac.updateTextMark(mark.id, in: book.generation, note: "Mac offline edit")
        try await ipad.updateTextMark(mark.id, in: book.generation, note: "iPad offline edit")
        let macChange = try await pendingMark(mac, id: mark.id)
        let ipadChange = try await pendingMark(ipad, id: mark.id)
        let macRecord = ReaderRemoteRecord(change: macChange, systemFields: Data([4]))
        let ipadRecord = ReaderRemoteRecord(change: ipadChange, systemFields: Data([5]))
        _ = try await mac.applyCloudCatalogPage([ipadRecord], account: "marks", checkpoint: Data([4]))
        try await ipad.resolveCloudConflict(macRecord)
        _ = try await mac.applyCloudCatalogPage([ipadRecord], account: "marks", checkpoint: Data([5]))
        let macNotes = try await mac.textMarks(for: book.generation).sorted { $0.id < $1.id }
        let ipadNotes = try await ipad.textMarks(for: book.generation).sorted { $0.id < $1.id }
        precondition(macNotes == ipadNotes && macNotes.count == 2)
        precondition(Set(macNotes.map(\.note)) == ["Mac offline edit", "iPad offline edit"])
        precondition(macNotes.allSatisfy { $0.location == anchor && $0.color == .pink })

        try checkDeletedEbookConflictReplay(root, book: book, mark: mark, acknowledged: false)
        try checkDeletedEbookConflictReplay(root, book: book, mark: mark, acknowledged: true)
        print("Field-specific ebook edits preserved synced text and color; both offline notes converged without reviving a deleted copy")
    }

    private static func checkDeletedEbookConflictReplay(_ root: URL, book: ReaderBook, mark: ReaderTextMark,
                                                       acknowledged: Bool) throws {
        let url = root.appending(path: acknowledged ? "Confirmed Deletion.sqlite" : "Offline Deletion.sqlite")
        let database = try ReaderDatabase(url: url)
        let baseline = try [
            remote(book, kind: .book, id: book.id, version: "book"),
            remote(mark, kind: .textMark, id: mark.id, version: "initial"),
        ]
        try database.stageRemote(baseline)
        _ = try database.advanceCloudCheckpoint(account: "marks", checkpoint: Data([1]))
        try database.transaction {
            try database.updateTextMark(mark.id, note: "Local edition", color: nil)
        }
        // Both incoming operations sort below the pending UUID, so the same local edit
        // remains on the original ID through the intervening remote version.
        var remoteMark = mark
        remoteMark.note = "First remote edit"
        let first = try remote(remoteMark, kind: .textMark, id: mark.id, version: "!")
        try database.resolveServerConflict(first)
        let conflicted = try database.read(.textMark, as: ReaderTextMark.self)
        guard let copy = conflicted.first(where: { $0.id != mark.id && $0.note == remoteMark.note }) else {
            preconditionFailure("Missing the original conflict copy")
        }
        try database.transaction { try database.remove(.textMark, id: copy.id) }
        let deletion = try database.pendingChanges(limit: 10).first { $0.id == copy.id }!
        precondition(deletion.payload == nil)
        if acknowledged {
            _ = try database.prepareCloudUpload(for: deletion)
            try database.acknowledge(deletion, systemFields: Data([2]))
        }

        remoteMark.note = "Next remote edit"
        try database.resolveServerConflict(remote(remoteMark, kind: .textMark, id: mark.id, version: "#"))
        try database.resolveServerConflict(first)
        let remaining = try database.read(.textMark, as: ReaderTextMark.self)
        precondition(Set(remaining.map(\.note)) == ["Local edition", "Next remote edit"])
        let pendingCopy = try database.pendingChanges(limit: 10).first { $0.id == copy.id }
        precondition(pendingCopy == (acknowledged ? nil : deletion))
    }

    private static func checkManualReadingStatusSync(root: URL, source: URL) async throws {
        let macRoot = root.appending(path: "Mac")
        let mac = ReaderLibrary(root: macRoot)
        let ipad = ReaderLibrary(root: root.appending(path: "iPad"))
        let book = try await mac.importBook(from: source)
        func pendingBook(_ library: ReaderLibrary) async throws -> ReaderPendingChange {
            let changes = try await library.pendingCloudChanges()
            guard let change = changes.first(where: { $0.kind == .book && $0.id == book.id }) else {
                preconditionFailure("Missing pending book status")
            }
            return change
        }
        func send(_ change: ReaderPendingChange, from device: ReaderLibrary, to peer: ReaderLibrary, step: UInt8) async throws {
            let fields = Data([step])
            _ = try await device.prepareCloudUpload(for: change)
            _ = try await peer.applyCloudCatalogPage([.init(change: change, systemFields: fields)],
                                                     account: "reading-status", checkpoint: fields)
            try await device.acknowledgeCloudChange(change, systemFields: fields)
        }

        let initial = try await pendingBook(mac)
        try await send(initial, from: mac, to: ipad, step: 1)
        let lastPage = ReaderLocation(pageIndex: 1, progression: 1)
        try await ipad.savePosition(lastPage, for: book.id, reachedEnd: true)
        try await mac.setStatus(.wantToRead, for: book.id)
        let manual = try await pendingBook(mac)
        let automatic = try await pendingBook(ipad)
        let first = try JSONDecoder().decode(ReaderBook.self, from: manual.payload!)
        precondition(first.status == .wantToRead && first.manualStatusRevision?.sequence == 1)

        var otherReader = try JSONDecoder().decode(ReaderBook.self, from: automatic.payload!)
        otherReader.status = .reading
        otherReader.location = .init(pageIndex: 0)
        otherReader.positionRevision = .init(version: .init(deviceID: UUID().uuidString, sequence: 1), basedOn: nil, observed: [:])
        let stillReading = try remote(otherReader, kind: .book, id: book.id, version: "z-reading").change
        for (lhs, rhs) in [(automatic, stillReading), (stillReading, automatic)] {
            let merged = try ReaderCloudMerge.merge(local: lhs, remote: rhs, base: initial.payload)
            let state = try JSONDecoder().decode(ReaderBook.self, from: merged.payload!)
            precondition(state.status == .finished && state.manualStatusRevision == nil && state.readingPositions.count == 2)
        }

        // An automatic update with a larger catalog operation ID still loses the status conflict.
        let laterAutomatic = ReaderPendingChange(kind: .book, id: book.id, version: "z-automatic", payload: automatic.payload)
        let earlyManual = ReaderPendingChange(kind: .book, id: book.id, version: "a-manual", payload: manual.payload)
        for (local, remote) in [(laterAutomatic, earlyManual), (earlyManual, laterAutomatic)] {
            let merged = try ReaderCloudMerge.merge(local: local, remote: remote, base: initial.payload)
            let current = try JSONDecoder().decode(ReaderBook.self, from: merged.payload!)
            precondition(current.status == .wantToRead && current.manualStatusRevision == first.manualStatusRevision)
            precondition(current.location == lastPage)
        }

        try await send(manual, from: mac, to: ipad, step: 2)
        let combined = try await pendingBook(ipad)
        try await send(combined, from: ipad, to: mac, step: 3)
        let synchronized = try await mac.snapshot().books.first!
        precondition(synchronized.status == .wantToRead && synchronized.location == lastPage)

        let reopened = ReaderLibrary(root: macRoot)
        let earlierPage = ReaderLocation(pageIndex: 0, progression: 0.5)
        try await reopened.savePosition(earlierPage, for: book.id, reachedEnd: false,
                                        observingStatus: .init(manualRevision: book.manualStatusRevision))
        let afterDelayedNavigation = try await reopened.snapshot().books.first!
        precondition(afterDelayedNavigation.status == .wantToRead && afterDelayedNavigation.location == earlierPage)
        try await reopened.savePosition(.init(pageIndex: 0, progression: 0.6), for: book.id, reachedEnd: false,
                                        observingStatus: .init(manualRevision: synchronized.manualStatusRevision))
        let resumed = try await reopened.snapshot().books.first!
        precondition(resumed.status == .reading && resumed.manualStatusRevision == synchronized.manualStatusRevision)
        try await reopened.savePosition(lastPage, for: book.id, reachedEnd: true,
                                        observingStatus: .init(manualRevision: resumed.manualStatusRevision))
        try await reopened.savePosition(earlierPage, for: book.id, reachedEnd: false,
                                        observingStatus: .init(manualRevision: resumed.manualStatusRevision))
        let revisited = try await reopened.snapshot().books.first!
        precondition(revisited.status == .finished && revisited.manualStatusRevision == resumed.manualStatusRevision)
        let afterStaleReading = try ReaderCloudMerge.reconcilingReadingState(
            in: JSONEncoder().encode(resumed), with: JSONEncoder().encode(revisited))
        let afterReplay = try JSONDecoder().decode(ReaderBook.self, from: afterStaleReading!)
        precondition(afterReplay.status == .finished)

        try await reopened.setStatus(.unread, for: book.id)
        try await ipad.setStatus(.finished, for: book.id)
        let one = try await pendingBook(reopened)
        let two = try await pendingBook(ipad)
        let left = try JSONDecoder().decode(ReaderBook.self, from: one.payload!)
        let right = try JSONDecoder().decode(ReaderBook.self, from: two.payload!)
        precondition(left.manualStatusRevision?.sequence == 2 && right.manualStatusRevision?.sequence == 2)
        let chosen = left.manualStatusRevision! > right.manualStatusRevision! ? left : right
        for (local, remote) in [(one, two), (two, one)] {
            let merged = try ReaderCloudMerge.merge(local: local, remote: remote, base: combined.payload)
            let result = try JSONDecoder().decode(ReaderBook.self, from: merged.payload!)
            precondition(result.status == chosen.status && result.manualStatusRevision == chosen.manualStatusRevision)
        }

        var legacy = chosen
        legacy.title = "Older catalog metadata"
        legacy.manualStatusRevision = nil
        legacy.status = .reading
        let legacyPayload = try JSONEncoder().encode(legacy)
        let chosenPayload = try JSONEncoder().encode(chosen)
        let preserved = try ReaderCloudMerge.reconcilingReadingState(in: legacyPayload, with: chosenPayload)
        let fromLegacy = try JSONDecoder().decode(ReaderBook.self, from: preserved!)
        precondition(fromLegacy.status == chosen.status && fromLegacy.manualStatusRevision == chosen.manualStatusRevision)
        precondition(fromLegacy.title == legacy.title)

        let archive = try ReaderCloudMerge.restoringReadingStatus(in: legacyPayload, over: chosenPayload)
        let restored = try JSONDecoder().decode(ReaderBook.self, from: archive!)
        precondition(restored.status == legacy.status && restored.manualStatusRevision?.sequence == 3)
    }

    private static func checkConcurrentCollectionMoves(root: URL) async throws {
        let mac = ReaderLibrary(root: root.appending(path: "Mac"))
        let ipad = ReaderLibrary(root: root.appending(path: "iPad"))
        let collection = ReaderCollection(name: "Offline Reading")
        let books = (1...4).map { number in
            ReaderBook(id: String(repeating: String(number), count: 64), format: .pdf, bytes: 1200,
                       addedAt: .distantPast, title: "Book \(number)", author: "")
        }
        let members = books.enumerated().map { index, book in
            ReaderCollectionEntry(collectionID: collection.id, bookID: book.id, order: index < 2 ? 1 : Double(index))
        }
        let identifiers = books.map(\.id)
        let baseline = try [remote(collection, kind: .collection, id: collection.id, version: "collection")]
            + books.map { try remote($0, kind: .book, id: $0.id, version: "initial-book") }
            + members.map { try remote($0, kind: .membership, id: $0.id, version: "initial-order") }
        for device in [mac, ipad] {
            _ = try await device.applyCloudCatalogPage(baseline, account: "collection", checkpoint: Data([1]))
        }

        func order(_ library: ReaderLibrary) async throws -> [String] {
            try await library.snapshot().entries.sorted(by: ReaderCollectionEntry.comesBefore).map(\.bookID)
        }
        func change(_ library: ReaderLibrary, only member: ReaderCollectionEntry) async throws -> ReaderPendingChange {
            let pending = try await library.pendingCloudChanges().filter { $0.kind == .membership }
            precondition(pending.map(\.id) == [member.id])
            return pending[0]
        }
        func send(_ change: ReaderPendingChange, from device: ReaderLibrary, to peer: ReaderLibrary, step: UInt8) async throws {
            let fields = Data([step])
            _ = try await device.prepareCloudUpload(for: change)
            _ = try await peer.applyCloudCatalogPage([.init(change: change, systemFields: fields)],
                                                     account: "collection", checkpoint: fields)
            try await device.acknowledgeCloudChange(change, systemFields: fields)
        }

        // Legacy ranks for the first two members are equal. A new placement must update just the moved member.
        guard let upward = ReaderCollectionOrder.Placement(dragging: identifiers[2], onto: identifiers[1],
                                                            displayed: identifiers) else {
            preconditionFailure("Missing upward collection drop")
        }
        try await mac.moveBook(identifiers[2], to: upward, in: collection.id)
        try await ipad.moveBook(identifiers[3], to: .before(identifiers[0]), in: collection.id)
        let firstMove = try await change(mac, only: members[2])
        let secondMove = try await change(ipad, only: members[3])
        try await send(firstMove, from: mac, to: ipad, step: 2)
        try await send(secondMove, from: ipad, to: mac, step: 3)
        let expected = [identifiers[3], identifiers[0], identifiers[2], identifiers[1]]
        let macOrder = try await order(mac)
        let ipadOrder = try await order(ipad)
        precondition(macOrder == expected && ipadOrder == expected)

        let moved = try JSONDecoder().decode(ReaderCollectionEntry.self, from: firstMove.payload!)
        let initialMember = try JSONEncoder().encode(members[2])
        var alternate = moved
        alternate.place(between: members[3], and: nil)
        let earlier = ReaderPendingChange(kind: .membership, id: moved.id, version: "a-first-move", payload: firstMove.payload)
        let later = try remote(alternate, kind: .membership, id: moved.id, version: "z-other-move").change
        for (local, remote) in [(earlier, later), (later, earlier)] {
            let result = try ReaderCloudMerge.merge(local: local, remote: remote, base: initialMember)
            let winner = try JSONDecoder().decode(ReaderCollectionEntry.self, from: result.payload!)
            precondition(winner == alternate)
        }
        var oldMove = moved
        oldMove.order = 9
        oldMove.orderKey = nil
        let legacyMove = try remote(oldMove, kind: .membership, id: moved.id, version: "z-legacy-move").change
        let modernMove = ReaderPendingChange(kind: .membership, id: moved.id, version: "a-modern-move", payload: firstMove.payload)
        let merged = try ReaderCloudMerge.merge(local: modernMove, remote: legacyMove, base: initialMember)
        let selected = try JSONDecoder().decode(ReaderCollectionEntry.self, from: merged.payload!)
        precondition(selected.order == 9 && selected.orderKey == nil)

        var oldCopy = moved
        oldCopy.orderKey = nil
        let legacy = try remote(oldCopy, kind: .membership, id: moved.id, version: "legacy-unchanged-order")
        _ = try await mac.applyCloudCatalogPage([legacy], account: "collection", checkpoint: Data([4]))
        let retained = try await mac.snapshot().entries.first { $0.id == moved.id }
        precondition(retained?.orderKey == moved.orderKey)
        let repaired = try await change(mac, only: members[2])
        try await send(repaired, from: mac, to: ipad, step: 5)

        try await mac.removeBook(identifiers[2], from: collection.id)
        try await ipad.moveBook(identifiers[2], to: .end, in: collection.id)
        let removal = try await change(mac, only: members[2])
        let staleMove = try await change(ipad, only: members[2])
        _ = try await mac.applyCloudCatalogPage([.init(change: staleMove, systemFields: Data([6]))],
                                               account: "collection", checkpoint: Data([6]))
        try await send(removal, from: mac, to: ipad, step: 7)
        let afterRemoval = expected.filter { $0 != identifiers[2] }
        let macRemoved = try await order(mac)
        let ipadRemoved = try await order(ipad)
        precondition(macRemoved == afterRemoval && ipadRemoved == afterRemoval)
        let allBooks = try await ipad.snapshot().books
        precondition(Set(allBooks.map(\.id)) == Set(identifiers))

        try await ipad.addBooks([identifiers[2]], to: collection.id)
        let readded = try await change(ipad, only: members[2])
        try await send(readded, from: ipad, to: mac, step: 8)
        let macReadded = try await order(mac)
        let ipadReadded = try await order(ipad)
        precondition(macReadded == afterRemoval + [identifiers[2]] && ipadReadded == macReadded)

        // Drop the first book onto the last. Only the dragged member is uploaded.
        guard let downward = ReaderCollectionOrder.Placement(dragging: identifiers[3], onto: identifiers[2],
                                                              displayed: ipadReadded) else {
            preconditionFailure("Missing downward collection drop")
        }
        try await ipad.moveBook(identifiers[3], to: downward, in: collection.id)
        let movedToEnd = try await change(ipad, only: members[3])
        try await send(movedToEnd, from: ipad, to: mac, step: 9)
        let receivedOrder = try await order(mac)
        let reopenedOrder = try await order(ReaderLibrary(root: root.appending(path: "iPad")))
        precondition(receivedOrder == identifiers && reopenedOrder == identifiers)

        // A stale drop target, a drop onto itself, and an already satisfied move are no-ops.
        try await ipad.moveBook(identifiers[3], to: .after("missing"), in: collection.id)
        try await ipad.moveBook(identifiers[3], to: .after(identifiers[3]), in: collection.id)
        try await ipad.moveBook(identifiers[3], to: .after(identifiers[2]), in: collection.id)
        let afterNoOps = try await ipad.pendingCloudChanges().filter { $0.kind == .membership }
        precondition(afterNoOps.isEmpty)

        let deleted = ReaderPendingChange(kind: .collection, id: collection.id, version: "deleted-collection", payload: nil)
        _ = try await ipad.applyCloudCatalogPage([.init(change: deleted, systemFields: Data([10]))],
                                                account: "collection", checkpoint: Data([10]))
        let withoutCollection = try await ipad.snapshot()
        precondition(withoutCollection.collections.isEmpty && withoutCollection.entries.isEmpty
                     && Set(withoutCollection.books.map(\.id)) == Set(identifiers))
        let backup = try await ipad.freezeBackup()
        precondition(backup.catalog.records.allSatisfy { $0.kind != .membership })

        var lower = members[0]
        let upper = members[1]
        for index in 0..<1_000 {
            let identity = String(repeating: "f", count: 54) + String(format: "%010x", index)
            var insertion = ReaderCollectionEntry(collectionID: collection.id, bookID: identity, order: 0)
            insertion.place(between: lower, and: upper)
            precondition(insertion.hasValidOrderKey && lower.position.lexicographicallyPrecedes(insertion.position)
                         && insertion.position.lexicographicallyPrecedes(upper.position))
            lower = insertion
        }
    }

    private static func checkOfflineReadingTracksSelectedRevision(in root: URL) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = (0..<4).map { root.appending(path: "Revision \($0).pdf") }
        for (index, file) in files.enumerated() { try makePDF(file, pages: 4 - index) }
        let origin = ReaderLibrary(root: root.appending(path: "Source"))
        let book = try await origin.importBook(from: files[0])
        let pages = ReaderPDFAnchor.originalPages(count: 4)
        let first = try await origin.savePDFRevision(from: files[1], bookID: book.id, expectedParent: nil,
                                                     pages: Array(pages.prefix(3)))
        let second = try await origin.savePDFRevision(from: files[2], bookID: book.id, expectedParent: first.id,
                                                      pages: Array(pages.prefix(2)))
        let third = try await origin.savePDFRevision(from: files[3], bookID: book.id, expectedParent: second.id,
                                                     pages: Array(pages.prefix(1)))

        @Sendable func recordSelecting(_ revision: ReaderPDFRevision) throws -> ReaderRemoteRecord {
            var selected = book
            selected.pdfRevisionID = revision.id
            return try remote(selected, kind: .book, id: book.id, version: UUID().uuidString)
        }

        let peer = ReaderLibrary(root: root.appending(path: "Receiver"))
        let catalog = try [first, second, third].map { revision in
            try remote(revision, kind: .pdfRevision, id: revision.id, version: UUID().uuidString)
        }
        _ = try await peer.applyCloudCatalogPage(catalog + [try recordSelecting(first)], account: "offline", checkpoint: Data([1]))

        // Returning from a transfer is insufficient if the promised file never arrived.
        do {
            try await peer.prepareOfflineReading(book.generation) { request in
                if case .original(let selected) = request {
                    _ = try await peer.installCloudFile(files[0], for: selected)
                }
            }
            preconditionFailure("A missing selected PDF revision was reported ready")
        } catch ReaderFailure.missingBook {}
        let partial = try await peer.snapshot()
        precondition(partial.localOriginals == [book.id] && partial.localBooks.isEmpty)

        actor Transfers {
            private(set) var ids: [String] = []
            func add(_ id: String) { ids.append(id) }
        }
        let transfers = Transfers()
        try await peer.prepareOfflineReading(book.generation) { request in
            guard case .pdf(let revision) = request else {
                preconditionFailure("An existing original was requested again")
            }
            await transfers.add(revision.id)
            if revision.id == first.id {
                do {
                    try await peer.removeDownloadedFile(book)
                    preconditionFailure("The original was evicted during its offline download")
                } catch ReaderFailure.bookOpenForReading {}
                _ = try await peer.applyCloudCatalogPage([try recordSelecting(second)],
                                                         account: "offline", checkpoint: Data([2]))
                throw ReaderFailure.cloudFileNotReady // This transfer was superseded.
            } else if revision.id == second.id {
                _ = try await peer.installCloudRevision(files[2], for: revision)
                _ = try await peer.applyCloudCatalogPage([try recordSelecting(third)],
                                                         account: "offline", checkpoint: Data([3]))
            } else {
                precondition(revision.id == third.id)
                _ = try await peer.installCloudRevision(files[3], for: revision)
            }
        }
        let order = await transfers.ids
        precondition(order == [first.id, second.id, third.id])
        let ready = try await peer.snapshot()
        precondition(ready.books.first?.pdfRevisionID == third.id && ready.localBooks == [book.id])
        let selectedFile = try await peer.file(for: third)
        let actualBytes = try Data(contentsOf: selectedFile)
        let expectedBytes = try Data(contentsOf: files[3])
        precondition(actualBytes == expectedBytes)
        try await peer.prepareOfflineReading(book.generation) { _ in preconditionFailure("A local file was downloaded twice") }

        let superseded = try await peer.preparePDFReadingRevision(third.id, for: book.generation) { revision in
            precondition(revision.id == third.id)
            _ = try await peer.applyCloudCatalogPage([try recordSelecting(second)], account: "offline", checkpoint: Data([4]))
        }
        precondition(superseded == nil, "A completed download returned a revision that was no longer selected")
        let chosen = try await peer.preparePDFReadingRevision(second.id, for: book.generation) { revision in
            precondition(revision.id == second.id)
        }
        guard let chosen else { preconditionFailure("The selected, installed PDF revision was not prepared") }
        precondition(chosen.book.pdfRevisionID == second.id && chosen.revision?.id == second.id)
        let preparedBytes = try Data(contentsOf: chosen.file)
        let expectedSelectedBytes = try Data(contentsOf: files[2])
        precondition(preparedBytes == expectedSelectedBytes)
        let delayedFailure = try await peer.preparePDFReadingRevision(second.id, for: book.generation) { _ in
            _ = try await peer.applyCloudCatalogPage([try recordSelecting(third)], account: "offline", checkpoint: Data([5]))
            throw ReaderFailure.cloudFileNotReady
        }
        precondition(delayedFailure == nil, "An error from a superseded download was reported")
        let staleOriginal = try await peer.preparePDFReadingRevision(nil, for: book.generation) { _ in
            preconditionFailure("A stale original-version request tried to download a revision")
        }
        precondition(staleOriginal == nil)
        print("PDF reader selection rejected late results and errors from obsolete revisions")

        try await peer.removeDownloadedFile(book)
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let pending = Task {
            defer { signal.finish() }
            try await peer.prepareOfflineReading(book.generation) { _ in
                signal.yield(())
                try await Task.sleep(for: .seconds(10))
                preconditionFailure("The cancelled transfer finished")
            }
        }
        var arrivals = entered.makeAsyncIterator()
        guard await arrivals.next() != nil else {
            try await pending.value
            preconditionFailure("Missing in-flight offline transfer")
        }
        pending.cancel()
        do {
            try await pending.value
            preconditionFailure("Cancelled offline download completed")
        } catch is CancellationError {}
        try await peer.removeDownloadedFile(book)
        let cancelled = try await peer.snapshot()
        precondition(cancelled.localBooks.isEmpty && cancelled.localOriginals.isEmpty)
        print("Offline PDF downloads followed a changing catalog selection, checked installed bytes and released the eviction lease")
    }

    private static func checkOpeningRefresh(_ root: URL) async throws {
        let file = try makeEPUB(in: root, name: "Late Reading Position",
                                chapterMarkup: "<html><body><p>The original reading position.</p></body></html>",
                                notesMarkup: "<html><body><p>The newer remote reading position.</p></body></html>", notesLinear: true)
        let origin = ReaderLibrary(root: root.appending(path: "Sender"))
        let book = try await origin.importBook(from: file)
        let publication = try ReaderEPUBPackage(file: file)
        func position(in index: Int) throws -> ReaderLocation {
            let chapter = try publication.chapter(at: index)
            return ReaderEPUBAnchor.location(in: chapter, range: 4..<4, revision: book.id,
                                             spineID: publication.spine[index].resource.id,
                                             sectionCount: publication.spine.count)!
        }
        let first = try position(in: 0)
        let latest = try position(in: 1)
        let originalPosition = try await origin.savePosition(first, for: book.id, reachedEnd: false)
        precondition(originalPosition?.location == first)
        let existingBookmark = ReaderBookmark(bookID: book.id, location: first, title: "Visible before downloading")
        try await origin.addBookmark(existingBookmark)
        let firstChapter = try publication.chapter(at: 0)
        let highlight = ReaderEPUBAnchor.location(in: firstChapter, range: 4..<12, revision: book.id,
                                                   spineID: publication.spine[0].resource.id,
                                                   sectionCount: publication.spine.count)!
        var note = ReaderTextMark(bookID: book.id, location: highlight, color: .green, note: "Catalog note")
        try await origin.saveTextMark(note)
        let initial = try await origin.pendingCloudChanges()
        _ = try await origin.savePosition(latest, for: book.id, reachedEnd: false, from: .init(current: originalPosition))
        let bookmark = ReaderBookmark(bookID: book.id, location: latest, title: "Arrived during rendering probe")
        try await origin.addBookmark(bookmark)
        note.note = "Edited while downloading"
        try await origin.saveTextMark(note)
        let updatedNote = note
        let incoming = try await origin.pendingCloudChanges().map {
            ReaderRemoteRecord(change: $0, systemFields: Data([2]))
        }

        let peer = ReaderLibrary(root: root.appending(path: "Receiver"))
        _ = try await peer.applyCloudCatalogPage(initial.map { .init(change: $0, systemFields: Data([1])) },
                                                account: "opening", checkpoint: Data([1]))
        guard let preview = try await peer.readingPreview(for: book.id) else {
            preconditionFailure("Cloud-only records could not be previewed")
        }
        precondition(preview.book.generation == book.generation && preview.bookmarks == [existingBookmark])
        precondition(preview.marks.count == 1 && preview.marks.first?.id == note.id
                     && preview.marks.first?.note == "Catalog note")
        do {
            _ = try await peer.file(for: preview.book)
            preconditionFailure("Preview unexpectedly downloaded the book")
        } catch ReaderFailure.missingBook {}

        let prepared = try await peer.prepareReading(book.id) { target, edition in
            precondition(target.location == first && edition == nil)
            let whileWaiting = try await peer.readingPreview(for: target.id)
            precondition(whileWaiting?.bookmarks == [existingBookmark] && whileWaiting?.marks == preview.marks)
            return try await peer.installCloudFile(file, for: target)
        } supportsNativeReflow: { downloaded, format in
            precondition(format == .epub && downloaded != file)
            do {
                _ = try await peer.applyCloudCatalogPage(incoming, account: "opening", checkpoint: Data([2]))
            } catch {
                preconditionFailure("Could not deliver the newer position: \(error)")
            }
            return true
        }
        precondition(prepared.book.primaryPosition?.location == latest && Set(prepared.bookmarks.map(\.id))
                     == [existingBookmark.id, bookmark.id])
        let afterOpening = try await peer.readingPreview(for: book.id)
        precondition(afterOpening?.marks == [updatedNote])
        precondition(prepared.edition == nil && prepared.nativeReflow)
        let receivedPublication = try ReaderEPUBPackage(file: prepared.file)
        let receivedChapter = try receivedPublication.chapter(at: 1)
        precondition(ReaderEPUBAnchor.resolve(prepared.book.location!, in: receivedChapter, revision: book.id) == 4..<4)

        do {
            _ = try await peer.prepareReading(book.id) { target, _ in
                try await peer.file(for: target)
            } supportsNativeReflow: { _, _ in
                do { try await peer.setRemoved(true, for: book.id) }
                catch { preconditionFailure("Could not remove the overdue opening: \(error)") }
                return true
            }
            preconditionFailure("A book removed during preparation was opened")
        } catch ReaderFailure.missingBook {}
        let removedPreview = try await peer.readingPreview(for: book.id)
        precondition(removedPreview == nil)

        for format in [ReaderFormat.azw3, .mobi] {
            let id = SHA256.hash(data: Data(format.rawValue.utf8)).map { String(format: "%02x", $0) }.joined()
            let cloudBook = ReaderBook(id: id, format: format, bytes: 1024, addedAt: .now, title: "Cloud Kindle", author: "")
            let kindleAnchor = ReaderLocation(selector: "kindle:pos:fid:0000:off:0000", quote: "Catalog Kindle text")
            let cloudBookmark = ReaderBookmark(bookID: id, location: kindleAnchor, title: "Kindle bookmark")
            let cloudMark = ReaderTextMark(bookID: id, location: kindleAnchor, color: .blue, note: "Kindle note")
            let other = ReaderLibrary(root: root.appending(path: format.rawValue))
            let records = try [
                remote(cloudBook, kind: .book, id: id, version: "catalog-book"),
                remote(cloudBookmark, kind: .bookmark, id: cloudBookmark.id, version: "catalog-bookmark"),
                remote(cloudMark, kind: .textMark, id: cloudMark.id, version: "catalog-note"),
            ]
            _ = try await other.applyCloudCatalogPage(records, account: "kindle-preview", checkpoint: Data([1]))
            let kindlePreview = try await other.readingPreview(for: id)
            precondition(kindlePreview?.book.format == format && kindlePreview?.bookmarks == [cloudBookmark]
                         && kindlePreview?.marks == [cloudMark])
            let snapshot = try await other.snapshot()
            precondition(snapshot.localBooks.isEmpty)
        }
        print("Cloud-only EPUB, AZW3 and MOBI exposed scoped bookmarks and notes without opening the original")
        print("Reader opening used the latest CloudKit catalog position and bookmark after probing the downloaded EPUB")
        if let converter = ProcessInfo.processInfo.environment["SYNOMANCER_READER_EBOOK_CONVERT"] {
            let kindleURL = try kindleFixture(file, converter: converter)
            let kindle = try await origin.importBook(from: kindleURL)
            let edition = try await origin.importDerivedEPUB(from: file, converter: "Opening fixture", for: kindle)
            let selected = try await origin.readingState(for: kindle.id)!.book
            let prepared = try await origin.prepareReading(kindle.id) { target, chosen in
                if let chosen {
                    precondition(chosen == edition)
                    return try await origin.file(for: chosen)
                }
                return try await origin.file(for: target)
            } supportsNativeReflow: { _, format in
                if format == .epub {
                    do { try await origin.selectEdition(nil, for: selected) }
                    catch { preconditionFailure("Could not change the edition during opening: \(error)") }
                    return false
                }
                precondition(format == .azw3)
                return true
            }
            precondition(prepared.book.epubRevisionID == nil && prepared.edition == nil && prepared.nativeReflow)
            let openingBytes = try Data(contentsOf: prepared.file)
            let originalBytes = try Data(contentsOf: kindleURL)
            precondition(openingBytes == originalBytes)
            print("Reader opening followed an AZW3 edition change during renderer selection")
        }
    }

    private static func checkCloudDownload(_ root: URL, source: URL, mismatched: URL, book: ReaderBook) async throws {
        let peer = ReaderLibrary(root: root)
        try await peer.stageCloudChanges([remote(book, kind: .book, id: book.id, version: "first-download")])
        _ = try await peer.advanceCloudCheckpoint("owner", to: Data([1]))
        func makeCheckpoint() async throws -> URL {
            let checkpoint = try await peer.bookDownloadCheckpoint(for: book.generation)
            defer { withExtendedLifetime(checkpoint.lease) {} }
            let partial = checkpoint.directory.appending(path: "Partial asset")
            try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
            return checkpoint.directory
        }
        let checkpoint = try await makeCheckpoint()
        let cloudOnly = try await peer.snapshot()
        precondition(cloudOnly.books.map(\.id) == [book.id] && cloudOnly.localBooks.isEmpty)
        precondition(cloudOnly.booksWithRemovableFiles == [book.id])
        try await peer.removeDownloadedFile(book)
        precondition(!FileManager.default.fileExists(atPath: checkpoint.path))
        do {
            _ = try await peer.installCloudFile(mismatched, for: book)
            preconditionFailure("An asset with a mismatched digest was accepted")
        } catch ReaderFailure.invalidCloudData {}
        _ = try await peer.installCloudFile(source, for: book)
        let downloaded = try await peer.snapshot()
        precondition(downloaded.localBooks == [book.id])
        try await peer.removeDownloadedFile(book)
        let evicted = try await peer.snapshot()
        precondition(evicted.books.map(\.id) == [book.id] && evicted.localBooks.isEmpty)

        _ = try await makeCheckpoint()
        let next = ReaderBookGeneration(bookID: book.id, number: book.generation.number + 1)
        let nextCheckpoint = ReaderCloudDownloadCache.bookDirectory(in: root, scope: next)
        try FileManager.default.createDirectory(at: nextCheckpoint, withIntermediateDirectories: true)
        try await peer.setRemoved(true, for: book.id)
        try await peer.closeDeletedBook(book.generation)
        try await peer.drainClosedFileCleanup()
        precondition(!FileManager.default.fileExists(atPath: checkpoint.path))
        precondition(FileManager.default.fileExists(atPath: nextCheckpoint.path))
    }

    private static func checkCatalogBeforeOriginalUpload(in root: URL, source: URL) async throws {
        let home = root.appending(path: "Origin")
        let origin = ReaderLibrary(root: home)
        let book = try await origin.importBook(from: source)
        let editedPDF = try await origin.savePDFRevision(from: source, bookID: book.id,
                                                       expectedParent: nil, pages: ReaderPDFAnchor.originalPages(count: 2))
        let initialProgress = try await origin.cloudProgress()
        precondition(initialProgress == .init(pendingRecords: 2, pendingFiles: 2, cleanupPending: false, lastSuccess: nil))
        let completedWithPendingFiles = try await origin.finishCloudSyncIfDrained()
        precondition(!completedWithPendingFiles)
        let newBook = try await origin.pendingCloudChanges(batch: .catalog)
        precondition(newBook.count == 1 && newBook[0].kind == .book)
        let revisions = try await origin.pendingCloudChanges(batch: .revisions)
        precondition(revisions.map(\.id) == [editedPDF.id])
        try await origin.stageOriginalUploadBeforePublishing(newBook[0], for: book)

        let staged = try await origin.pendingCloudChanges(batch: .catalog)
        guard let first = staged.first, let payload = first.payload else { preconditionFailure("Missing initial catalog record") }
        let advertised = try JSONDecoder().decode(ReaderBook.self, from: payload)
        precondition(first.version != newBook[0].version && advertised.originalFileUploaded == false
                     && advertised.pdfRevisionID == editedPDF.id)
        let beforeCatalog = try await origin.pendingCloudOriginalUploads()
        precondition(beforeCatalog.isEmpty)
        let peer = ReaderLibrary(root: root.appending(path: "Peer"))
        let fields = Data([1])
        _ = try await origin.prepareCloudUpload(for: first)
        try await origin.acknowledgeCloudChange(first, systemFields: fields)
        _ = try await peer.applyCloudCatalogPage([.init(change: first, systemFields: fields)],
                                                account: "before-original", checkpoint: Data([1]))
        let unavailable = try await peer.snapshot()
        precondition(unavailable.books.map(\.id) == [book.id] && unavailable.cloudBooks.isEmpty && unavailable.localBooks.isEmpty)
        let peerQueue = try await peer.pendingCloudOriginalUploads()
        precondition(peerQueue.isEmpty)
        let peerProgress = try await peer.cloudProgress()
        precondition(peerProgress == .init(pendingRecords: 0, pendingFiles: 0, cleanupPending: false, lastSuccess: nil))
        var legacy = advertised
        legacy.originalFileUploaded = nil
        _ = try await peer.applyCloudCatalogPage([remote(legacy, kind: .book, id: book.id, version: "legacy-draft")],
                                                account: "before-original", checkpoint: Data([2]))
        let stillUnavailable = try await peer.snapshot()
        precondition(stillUnavailable.books.first?.originalFileUploaded == false && stillUnavailable.cloudBooks.isEmpty)

        // A restarted uploader can discover its work from the acknowledged catalog and local original.
        let reopened = ReaderLibrary(root: home)
        let originalQueue = try await reopened.pendingCloudOriginalUploads()
        precondition(originalQueue.map(\.id) == [book.id])
        let publishedProgress = try await reopened.cloudProgress()
        precondition(publishedProgress == .init(pendingRecords: 1, pendingFiles: 2, cleanupPending: false, lastSuccess: nil))
        do {
            try await reopened.removeDownloadedFile(book)
            preconditionFailure("An original was evicted after only confirming the catalog")
        } catch ReaderFailure.cloudFileNotReady {}
        try await reopened.updateMetadata(book.id, title: "Edited while uploading", author: "Reader")
        try await reopened.confirmCloudOriginal(book.generation)
        let awaitingReceipt = try await reopened.snapshot()
        precondition(awaitingReceipt.cloudBooks.isEmpty && awaitingReceipt.localBooks == [book.id])
        let awaitingUpload = try await reopened.pendingCloudOriginalUploads()
        precondition(awaitingUpload.isEmpty)
        let readinessProgress = try await reopened.cloudProgress()
        precondition(readinessProgress == .init(pendingRecords: 2, pendingFiles: 1, cleanupPending: false, lastSuccess: nil))
        do {
            try await reopened.removeDownloadedFile(book)
            preconditionFailure("An original was evicted before confirming its availability in the catalog")
        } catch ReaderFailure.cloudFileNotReady {}

        let readyChanges = try await reopened.pendingCloudChanges(batch: .catalog)
        guard let ready = readyChanges.first, let readyPayload = ready.payload else { preconditionFailure("Missing readiness update") }
        let confirmedBook = try JSONDecoder().decode(ReaderBook.self, from: readyPayload)
        precondition(confirmedBook.originalFileUploaded == true && confirmedBook.title == "Edited while uploading")
        _ = try await reopened.prepareCloudUpload(for: revisions[0])
        try await reopened.acknowledgeCloudChange(revisions[0], systemFields: Data([2]))
        _ = try await reopened.prepareCloudUpload(for: ready)
        try await reopened.acknowledgeCloudChange(ready, systemFields: Data([3]))
        let successDate = Date(timeIntervalSince1970: 1_800_000_000)
        let completed = try await reopened.finishCloudSyncIfDrained(at: successDate)
        precondition(completed)
        try await reopened.resetCloudCheckpoint("before-original")
        let afterRestart = ReaderLibrary(root: home)
        let completedProgress = try await afterRestart.cloudProgress()
        precondition(completedProgress == .init(pendingRecords: 0, pendingFiles: 0, cleanupPending: false,
                                                lastSuccess: successDate))
        let peerAfterSync = try await peer.cloudProgress()
        precondition(peerAfterSync.lastSuccess == nil)
        _ = try await peer.applyCloudCatalogPage([.init(change: ready, systemFields: Data([3])),
                                                 .init(change: revisions[0], systemFields: Data([2]))],
                                                account: "before-original", checkpoint: Data([3]))
        let available = try await peer.snapshot()
        precondition(available.cloudBooks == [book.id] && available.localBooks.isEmpty)
        let lateDraft = ReaderPendingChange(kind: first.kind, id: first.id, version: "old-draft-reissued", payload: first.payload)
        _ = try await peer.applyCloudCatalogPage([.init(change: lateDraft, systemFields: Data([4]))],
                                                account: "before-original", checkpoint: Data([4]))
        let repaired = try await peer.snapshot()
        precondition(repaired.books.first?.originalFileUploaded == true)
        let repairedChanges = try await peer.pendingCloudChanges(batch: .catalog)
        guard let correction = repairedChanges.first else { preconditionFailure("Missing readiness correction") }
        _ = try await peer.prepareCloudUpload(for: correction)
        try await peer.acknowledgeCloudChange(correction, systemFields: Data([5]))
        let afterRepair = try await peer.snapshot()
        precondition(afterRepair.cloudBooks == [book.id])
        let migration = ReaderLegacyCloudAsset(bookID: book.id, file: ReaderFileIdentity(book))
        let queued = try await peer.queueLegacyCloudAsset(migration)
        precondition(queued)
        try await peer.deferLegacyCloudAsset(migration, until: Date(timeIntervalSinceNow: 300))
        let deferredProgress = try await peer.cloudProgress()
        precondition(deferredProgress == .init(pendingRecords: 0, pendingFiles: 1, cleanupPending: false, lastSuccess: nil))
        let completedWithDeferredMigration = try await peer.finishCloudSyncIfDrained()
        precondition(!completedWithDeferredMigration)
        try await reopened.removeDownloadedFile(book)
        try await reopened.setRemoved(true, for: book.id)
        try await reopened.closeDeletedBook(book.generation)
        let pendingDeletion = try await afterRestart.cloudProgress()
        precondition(pendingDeletion.pendingRecords > 0 && pendingDeletion.pendingFiles == 0 && pendingDeletion.cleanupPending)
        let completedWithPendingCleanup = try await reopened.finishCloudSyncIfDrained()
        precondition(!completedWithPendingCleanup && pendingDeletion.lastSuccess == successDate)
    }

    private static func checkReadingPositionCompatibility(_ url: URL, id: String) throws {
        let db = try ReaderDatabase(url: url)
        var book = ReaderBook(id: id, format: .epub, bytes: 100, addedAt: Date(), title: "New client", author: "")
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let revision = ReaderPositionRevision(version: .init(deviceID: UUID().uuidString, sequence: 1),
                                              basedOn: nil, observed: [:])
        book.location = ReaderLocation(selector: "epubcfi(/6/4!/4/2:8)", resource: "chapter.xhtml", progression: 0.7,
                                       sectionProgression: 0.45, reachedPublicationEnd: false, pagePoint: .init(x: 0.2, y: 0.75))
        book.lastReadAt = date
        book.positionRevision = revision
        func fields(_ data: Data) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: data) as! [String: Any]
        }
        func change(_ record: [String: Any], _ version: String) throws -> ReaderPendingChange {
            .init(kind: .book, id: id, version: version, payload: try JSONSerialization.data(withJSONObject: record))
        }
        var current = try fields(JSONEncoder().encode(book))
        var full = current["location"] as! [String: Any]
        full["futureSelector"] = ["offset": 71]
        full["pagePoint"] = ["x": 0.2, "y": 0.75, "scale": 1.5]
        current["location"] = full
        let rich = try change(current, "new")
        var older = current
        older["title"] = "Edited on an older device"
        var partial = full.filter { !["futureSelector", "sectionProgression", "reachedPublicationEnd"].contains($0.key) }
        partial["pagePoint"] = ["x": 0.2, "y": 0.75]
        older["location"] = partial
        for keepsStamp in [true, false] {
            if !keepsStamp { older.removeValue(forKey: "positionRevision") }
            let sparse = try change(older, "old")
            for (lhs, rhs) in [(rich, sparse), (sparse, rich)] {
                for base in [nil, rich.payload, sparse.payload] {
                    let merged = try ReaderCloudMerge.merge(local: lhs, remote: rhs, base: base)
                    let record = try fields(merged.payload!)
                    precondition(record["alternateLocation"] == nil && record["positionRevision"] != nil)
                    precondition((record["location"] as? NSDictionary) == full as NSDictionary)
                }
            }
        }
        try db.stageRemote([.init(change: rich, systemFields: Data([1]))])
        _ = try db.advanceCloudCheckpoint(account: "positions", checkpoint: Data([1]))
        // The new offline event becomes primary. Its former primary sibling moves to the other slot.
        let other = ReaderPositionCandidate(location: .init(selector: "epubcfi(/6/8)", resource: "appendix.xhtml"),
                                            lastReadAt: date.addingTimeInterval(30),
                                            revision: .init(version: .init(deviceID: UUID().uuidString, sequence: 1),
                                                            basedOn: nil, observed: [:]))
        book.setReadingPositions([other, book.primaryPosition!])
        try db.save(book, kind: .book, id: id)
        let pending = try db.pendingChanges(limit: 1)[0]
        let persisted = try fields(pending.payload!)
        precondition((persisted["alternateLocation"] as? NSDictionary) == full as NSDictionary)
        precondition((persisted["location"] as? NSDictionary)?["futureSelector"] == nil)
        let merged = try ReaderCloudMerge.merge(local: pending, remote: change(older, "offline-title"), base: rich.payload)
        let record = try fields(merged.payload!)
        precondition((record["alternateLocation"] as? NSDictionary) == full as NSDictionary)
        precondition((record["location"] as? NSDictionary)?["resource"] as? String == "appendix.xhtml")
        print("Mixed-version reading positions preserved chapter progress, unknown locator fields and both offline branches")
    }

    private static func checkTextAnchorCompatibility(_ url: URL, book: ReaderBook) throws {
        let database = try ReaderDatabase(url: url)
        let location = ReaderLocation(selector: "epubcfi(/6/4!/4/2:8)", resource: "text/chapter.xhtml",
                                      spineID: "chapter", selectorVersion: 1, publicationRevision: book.id,
                                      quote: "Blue sparrow", pagePoint: .init(x: 0.28, y: 0.73))
        let note = ReaderTextMark(bookID: book.id, location: location, color: .pink, note: "Draft")
        let baseline = try JSONEncoder().encode(note)
        var record = try JSONSerialization.jsonObject(with: baseline) as! [String: Any]
        var anchor = record["location"] as! [String: Any]
        anchor["extendedSelector"] = "future-anchor"
        record["location"] = anchor
        let payload = try JSONSerialization.data(withJSONObject: record)
        let change = ReaderPendingChange(kind: .textMark, id: note.id, version: "newer-reader", payload: payload)
        try database.stageRemote([ReaderRemoteRecord(change: change, systemFields: Data([1]))])
        _ = try database.advanceCloudCheckpoint(account: "owner", checkpoint: Data([1]))
        try database.transaction { try database.updateTextMark(note.id, note: nil, color: .green) }
        let recolored = try database.read(.textMark, id: note.id, as: ReaderTextMark.self)
        precondition(recolored?.id == note.id && recolored?.color == .green)
        precondition(recolored?.note == note.note && recolored?.location == location)

        try database.transaction { try database.updateTextMark(note.id, note: "Edited offline", color: .blue) }
        guard let bytes = try database.pendingChanges(limit: 1).first?.payload,
              let edited = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let updated = edited["location"] as? [String: Any] else {
            preconditionFailure("Offline note edit was not stored")
        }
        precondition(edited["note"] as? String == "Edited offline")
        precondition(edited["color"] as? String == "blue")
        precondition(updated["extendedSelector"] as? String == "future-anchor")
        precondition(updated["spineID"] as? String == location.spineID)
        precondition(updated["publicationRevision"] as? String == book.id)

        let epub = ReaderBook(id: book.id, format: .epub, bytes: 1, addedAt: Date(), title: "EPUB", author: "")
        let catalog = try ReaderBackupCatalog(records: [
            .init(kind: .book, id: epub.id, payload: JSONEncoder().encode(epub)),
            .init(kind: .textMark, id: note.id, payload: bytes)
        ])
        let restored = try catalog.restoring(generations: [epub.id: 1])
        guard let restoredNote = restored.records.first(where: { $0.kind == .textMark }),
              let restoredFields = try JSONSerialization.jsonObject(with: restoredNote.payload) as? [String: Any],
              let restoredAnchor = restoredFields["location"] as? [String: Any] else {
            preconditionFailure("The EPUB note was not restored")
        }
        precondition(restoredNote.id != note.id && restoredFields["libraryGeneration"] as? Int == 1)
        precondition(restoredAnchor["extendedSelector"] as? String == "future-anchor")
        let restoredMark = try JSONDecoder().decode(ReaderTextMark.self, from: restoredNote.payload)
        precondition(restoredMark.location.pagePoint == location.pagePoint)

        let replacement = ReaderLocation(selector: "epubcfi(/6/6!/4/2:4)", quote: "Blue sparrow")
        try database.transaction { try database.relocateTextMark(note.id, to: replacement) }
        let relocated = try database.read(.textMark, id: note.id, as: ReaderTextMark.self)
        precondition(relocated?.id == note.id && relocated?.location == replacement)
        precondition(relocated?.note == "Edited offline" && relocated?.color == .blue)
    }

    private static func remote<T: Encodable>(_ value: T, kind: ReaderRecordKind, id: String, version: String) throws
        -> ReaderRemoteRecord {
        ReaderRemoteRecord(change: ReaderPendingChange(
            kind: kind, id: id, version: version, payload: try JSONEncoder().encode(value)), systemFields: Data([1]))
    }

    private static func checkSyncJournal(_ file: URL) throws {
        enum SimulatedFailure: Error { case duringApply }
        let database = try ReaderDatabase(url: file)
        var shelf = ReaderCollection(name: "First")
        try database.transaction { try database.save(shelf, kind: .collection, id: shelf.id) }
        guard let first = try database.pendingChanges(limit: 1).first else { preconditionFailure("Missing operation") }
        _ = try database.prepareCloudUpload(for: first)

        shelf.name = "Second"
        try database.transaction { try database.save(shelf, kind: .collection, id: shelf.id) }
        try database.acknowledge(first, systemFields: Data([1]))
        let staleUpload = try database.cloudUpload(for: first)
        precondition(staleUpload == nil)
        guard let second = try database.pendingChanges(limit: 1).first else {
            preconditionFailure("Late receipt removed the newer operation")
        }
        precondition(second.version != first.version)
        let upload = try database.prepareCloudUpload(for: second)
        precondition(upload?.systemFields == Data([1]))
        try database.acknowledge(second, systemFields: Data([2]))
        let currentFields = try database.cloudSystemFields(kind: .collection, id: shelf.id)
        precondition(currentFields == Data([2]))

        try database.applyRemoteBatch(account: "test", checkpoint: Data([1])) {}
        do {
            try database.applyRemoteBatch(account: "test", checkpoint: Data([2])) {
                shelf.name = "Rolled Back"
                try database.save(shelf, kind: .collection, id: shelf.id)
                throw SimulatedFailure.duringApply
            }
            preconditionFailure("Failed batch unexpectedly committed")
        } catch SimulatedFailure.duringApply {}

        let reopened = try ReaderDatabase(url: file)
        let checkpoint = try reopened.checkpoint(for: "test")
        let collections = try reopened.read(.collection, as: ReaderCollection.self)
        let pending = try reopened.pendingChanges(limit: 10)
        precondition(checkpoint == Data([1]))
        precondition(collections.first?.name == "Second")
        precondition(pending.isEmpty)
    }

    private static func makePDF(_ url: URL, pages: Int, raster: CGImage? = nil) throws {
        var box = CGRect(x: 0, y: 0, width: 200, height: 260)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for index in 0..<pages {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(gray: 0.1, alpha: 1)
            pdf.fill(CGRect(x: 10, y: 10, width: index + 20, height: 50))
            if index == 0, let raster { pdf.draw(raster, in: box) }
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }
}
