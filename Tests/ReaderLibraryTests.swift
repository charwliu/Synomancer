import CoreGraphics
import CoreText
import Foundation
import PDFKit

@main
struct ReaderLibraryTests {
    static func main() async throws {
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
        try await checkSearchIndex(root: temporary.appending(path: "Search"))
        try await checkLibraryBackup(root: temporary.appending(path: "Backups"), first: first, second: second)
        try await checkReadingPositionWriter(root: temporary.appending(path: "Positions"))
        try await checkWebAppearance(library, root: home, first: one, second: two)
        let original = try Data(contentsOf: first)
        let stored = try await library.file(for: one)
        let managedCopy = try Data(contentsOf: stored)
        precondition(managedCopy == original)

        let collection = try await library.addCollection(name: "Research")
        try await library.addBooks([one.id, two.id, one.id], to: collection.id)
        try await library.moveBook(two.id, before: one.id, in: collection.id)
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
        try checkTextAnchorCompatibility(temporary.appending(path: "locator.sqlite"), book: one)
        try await checkCloudDownload(temporary.appending(path: "PeerLibrary"), source: first,
                                     mismatched: second, book: one)
        try await checkPDFRevisions(reopened, book: one, original: first, inserting: second, in: temporary)
        try await checkPDFAnnotations(reopened, book: two, original: second)
        try await checkPrinting(original: second, book: two, in: temporary)
        try checkSearchablePDF(second)
        print("Reader library, search index, backup, CloudKit journal, PDF revisions, printing and text layer checks passed")
    }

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

        let reopened = ReaderLibrary(root: root)
        let cached = try await reopened.indexedSearchUnits(for: first)
        let search = ReaderSearchText.normalize("CAFÉ 阅读器 进度")
        let hits = try await reopened.searchIndexedText(search, in: first, unit: nil, limit: 8)
        precondition(cached == [0, 1] && hits.count == 1 && hits[0].unit == 1 && hits[0].passage == 1)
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
        let queue = try await reopened.pendingCloudChanges()
        precondition(queue.isEmpty)

        try await reopened.clearSearchIndex(for: first)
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
        precondition(restored.books.first { $0.id == two.id }?.removedAt != nil)
        precondition(restored.collections == [collection] && restored.entries.count == 2)
        precondition(restored.bookmarks.first?.location == location && restored.localBooks == [one.id, two.id])
        let overwrite = try await target.previewRestore(contents)
        try await target.restoreBackup(overwrite, replaceConflicts: true)
        restored = try await target.snapshot()
        precondition(restored.books.first { $0.id == one.id }?.location == location)
        precondition(restored.books.first { $0.id == one.id }?.pdfRevisionID == revision.id)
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

    private static func checkWebAppearance(_ library: ReaderLibrary, root: URL,
                                           first: ReaderBook, second: ReaderBook) async throws {
        let initial = try await library.webAppearance(for: first.id)
        precondition(initial == ReaderWebAppearance())
        let pending = try await library.pendingCloudChanges()
        let appearance = ReaderWebAppearance(theme: .dark, flow: .scrolled, font: .serif, textSize: 140,
                                             lineSpacing: .relaxed, letterSpacing: .wide, margins: .narrow,
                                             columns: .single, fixedZoom: .fitWidth)
        try await library.saveWebAppearance(appearance, for: first.id)
        let reopened = ReaderLibrary(root: root)
        let persisted = try await reopened.webAppearance(for: first.id)
        let other = try await reopened.webAppearance(for: second.id)
        let updatedPending = try await reopened.pendingCloudChanges()
        precondition(persisted == appearance && other == initial)
        precondition(pending == updatedPending)
        var reset = persisted
        reset.restorePublicationTypography()
        precondition(reset == ReaderWebAppearance(theme: .dark, flow: .scrolled, fixedZoom: .fitWidth))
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

    private static func checkPDFNavigation() {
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
        precondition(history.goBack(from: movedOnPage) == first)
        precondition(history.canGoForward)
        history.record(from: first, to: destination)
        precondition(!history.canGoForward)
        history.record(from: destination, to: next)
        history.retainPages([next.pageID, first.pageID])
        precondition(history.goBack(from: next) == first && !history.canGoBack)
        precondition(history.goForward(from: first) == next)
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
                try? await library.savePosition(location, for: book.id, reachedEnd: false)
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
    }

    @MainActor
    private static func checkPDFAnnotations(_ library: ReaderLibrary, book: ReaderBook, original: URL) async throws {
        let inkPath = [CGPoint(x: 30, y: 70), CGPoint(x: 75, y: 100), CGPoint(x: 115, y: 70)]
        let signaturePaths = [[CGPoint(x: 120, y: 50), CGPoint(x: 141, y: 67), CGPoint(x: 155, y: 50)],
                              [CGPoint(x: 146, y: 52), CGPoint(x: 169, y: 54)]]
        let viewport = CGRect(x: 24, y: 82, width: 88, height: 34)
        let fitted = ReaderPDFStrokeGeometry.fit(signaturePaths, inside: viewport)!
        let fittedBounds = ReaderPDFStrokeGeometry.bounds(of: fitted)
        precondition(fitted.count == signaturePaths.count && viewport.contains(fittedBounds))
        let inputs: [(ReaderPDFMark.Kind, CGRect, [[CGPoint]]?, String)] = [
            (.ink, CGRect(x: 27, y: 67, width: 91, height: 36), [inkPath], ""),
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
        try await peer.stageCloudChanges([
            remote(remoteBook, kind: .book, id: book.id, version: "current-revision"),
            remote(revision, kind: .pdfRevision, id: revision.id, version: "revision-asset"),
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

    private static func checkCloudDownload(_ root: URL, source: URL, mismatched: URL, book: ReaderBook) async throws {
        let peer = ReaderLibrary(root: root)
        try await peer.stageCloudChanges([remote(book, kind: .book, id: book.id, version: "first-download")])
        _ = try await peer.advanceCloudCheckpoint("owner", to: Data([1]))
        let cloudOnly = try await peer.snapshot()
        precondition(cloudOnly.books.map(\.id) == [book.id] && cloudOnly.localBooks.isEmpty)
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
    }

    private static func checkTextAnchorCompatibility(_ url: URL, book: ReaderBook) throws {
        let database = try ReaderDatabase(url: url)
        let location = ReaderLocation(selector: "epubcfi(/6/4!/4/2:8)", quote: "Blue sparrow")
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
        try database.transaction { try database.updateTextMark(note.id, note: "Edited offline", color: .blue) }
        guard let bytes = try database.pendingChanges(limit: 1).first?.payload,
              let edited = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let updated = edited["location"] as? [String: Any] else {
            preconditionFailure("Offline note edit was not stored")
        }
        precondition(edited["note"] as? String == "Edited offline")
        precondition(edited["color"] as? String == "blue")
        precondition(updated["extendedSelector"] as? String == "future-anchor")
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

        shelf.name = "Second"
        try database.transaction { try database.save(shelf, kind: .collection, id: shelf.id) }
        try database.acknowledge(first, systemFields: Data([1]))
        let staleUpload = try database.cloudUpload(for: first)
        precondition(staleUpload == nil)
        guard let second = try database.pendingChanges(limit: 1).first else {
            preconditionFailure("Late receipt removed the newer operation")
        }
        precondition(second.version != first.version)
        let upload = try database.cloudUpload(for: second)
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

    private static func makePDF(_ url: URL, pages: Int) throws {
        var box = CGRect(x: 0, y: 0, width: 200, height: 260)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for index in 0..<pages {
            pdf.beginPDFPage(nil)
            pdf.setFillColor(gray: 0.1, alpha: 1)
            pdf.fill(CGRect(x: 10, y: 10, width: index + 20, height: 50))
            pdf.endPDFPage()
        }
        pdf.closePDF()
    }
}
