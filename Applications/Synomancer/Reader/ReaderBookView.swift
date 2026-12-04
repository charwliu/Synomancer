import SwiftUI

struct ReaderBookView: View {
    private struct PendingResume {
        let request: ReaderPositionRequest
        let basis: ReaderPositionBasis
    }

    let bookID: String
    let positionWriter: ReaderReadingPositionWriter
    var initialLocation: ReaderLocation? = nil
    var canWritePosition: (() -> Bool)? = nil
    var onViewportLocation: ((ReaderLocation) -> Void)? = nil
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerTabBar) private var tabBar
    @State private var book: ReaderBook?
    @State private var edition: ReaderDerivedEPUB?
    @State private var file: URL?
    @State private var bookmarks: [ReaderBookmark] = []
    @State private var lastPosition: ReaderLocation?
    @State private var positionBasis = ReaderPositionBasis()
    @State private var openingPosition: ReaderPositionCandidate?
    @State private var pendingResume: PendingResume?
    @State private var error: String?
    @State private var jump: ReaderBookmark?
    @State private var library = ReaderLibrary.shared
    @State private var cloud = ReaderCloudController.shared
    @State private var loadedRevision: UUID?
    @State private var loadID = UUID()
    @State private var readingLease: ReaderReadingLease?

    var body: some View {
        VStack(spacing: 0) {
            if (book == nil || file == nil), let tabBar { tabBar }
            if let book, let file {
                if book.format == .pdf {
                    ReaderPDFView(
                        file: file, book: book, jump: jump, library: library,
                        onLocation: updateLocation, initialLocation: initialLocation, bookmarkPanel: bookmarkPanel,
                        readingLease: readingLease, resumeRequest: pendingResume?.request,
                        onPositionRestored: didRestorePDFPosition, onResume: didResumePosition)
                    .id(book.generation)
                } else {
                    ReaderWebBookView(
                        file: file, book: book, jump: jump, library: library, edition: edition, onLocation: updateLocation,
                        bookmarkPanel: bookmarkPanel, readingLease: readingLease, resumeRequest: pendingResume?.request,
                        onPositionRestored: confirmOpeningPosition, onResume: didResumePosition)
                    .id(edition?.id ?? book.generation.key)
                }
            } else if let error {
                ContentUnavailableView {
                    Label("Could Not Open Book", systemImage: "book.closed")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Opening Book")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environment(\.readerBookToolbar, bookToolbar)
        .task(id: cloud.libraryRevision) { await load() }
        .onDisappear { closeReader() }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            if loadedRevision == nil, error != nil {
                Task { await load() }
                return
            }
            guard loadedRevision == cloud.libraryRevision else { return }
            let expected = cloud.libraryRevision
            Task {
                do {
                    let snapshot = try await library.snapshot()
                    guard expected == cloud.libraryRevision else { return }
                    if let updated = snapshot.books.first(where: { $0.id == bookID && $0.removedAt == nil }) {
                        if book?.generation != updated.generation || book?.epubRevisionID != updated.epubRevisionID {
                            await load()
                            return
                        }
                        book = updated
                        bookmarks = snapshot.bookmarks.filter { $0.bookID == bookID }
                    } else {
                        closeReader()
                        error = ReaderFailure.missingBook.localizedDescription
                    }
                } catch {
                    if expected == cloud.libraryRevision { self.error = error.localizedDescription }
                }
            }
        }
    }

    private var bookToolbar: ReaderBookToolbar {
        let latest = book?.primaryPosition
        let alternate = book?.alternatePosition
        let resumeLatest: (() -> Void)? = if let latest, alternate != nil ||
            (latest != positionBasis.current && latest.location != lastPosition) {
            { resume(latest, resolving: alternate) }
        } else { nil }
        let resumeAlternate: (() -> Void)? = if let alternate {
            { resume(alternate, resolving: latest) }
        } else { nil }
        return ReaderBookToolbar(continueLatest: resumeLatest, continueOther: resumeAlternate,
                                 canBookmark: lastPosition != nil, addBookmark: addBookmark)
    }

    private func resume(_ position: ReaderPositionCandidate, resolving other: ReaderPositionCandidate?) {
        pendingResume = .init(request: .init(location: position.location),
                              basis: .init(current: position, resolving: other))
    }

    private func didRestorePDFPosition(_ location: ReaderLocation) {
        guard let openingPosition, let pageID = location.pdfPageID,
              ReaderPDFAnchor.pageID(for: openingPosition.location) == pageID else { return }
        confirmOpeningPosition()
    }

    private func confirmOpeningPosition() {
        guard let openingPosition else { return }
        positionBasis = .init(current: openingPosition)
        self.openingPosition = nil
    }

    private func didResumePosition(_ id: UUID, _ location: ReaderLocation?, _ reachedEnd: Bool) {
        guard let pendingResume, pendingResume.request.id == id else { return }
        self.pendingResume = nil
        guard let location else { return }
        positionBasis = pendingResume.basis
        updateLocation(location, reachedEnd, true)
    }

    private var bookmarkPanel: ReaderBookmarkPanel {
        ReaderBookmarkPanel(bookmarks: bookmarks, select: { bookmark in
            jump = ReaderBookmark(bookID: bookmark.bookID, location: bookmark.location, title: bookmark.title)
        }, remove: { bookmark in
            Task {
                do {
                    try await library.deleteBookmark(bookmark.id)
                    bookmarks.removeAll { $0.id == bookmark.id }
                    notify()
                } catch { self.error = error.localizedDescription }
            }
        })
    }

    private func load() async {
        let expected = cloud.libraryRevision
        closeReader()
        let request = loadID
        error = nil
        lastPosition = nil
        jump = nil
        bookmarks = []
        loadedRevision = nil
        do {
            await positionWriter.flush(bookID: bookID)
            guard expected == cloud.libraryRevision, request == loadID, !Task.isCancelled else { return }
            let resolvedLibrary = try await ReaderLibrary.shared.currentLibrary()
            let snapshot = try await resolvedLibrary.snapshot()
            guard let book = snapshot.books.first(where: { $0.id == bookID && $0.removedAt == nil }) else {
                throw ReaderFailure.missingBook
            }
            let lease = try await resolvedLibrary.acquireReadingLease(for: book.generation)
            let url: URL
            let edition: ReaderDerivedEPUB?
            if let id = book.epubRevisionID {
                guard let derived = try await resolvedLibrary.derivedEPUB(id, for: book.generation)
                else { throw ReaderFailure.cloudFileNotReady }
                edition = derived
                url = try await cloud.file(for: derived, library: resolvedLibrary)
            } else {
                edition = nil
                url = try await cloud.file(for: book)
            }
            guard expected == cloud.libraryRevision, request == loadID, !Task.isCancelled else { return }
            library = resolvedLibrary
            loadedRevision = expected
            readingLease = lease
            self.edition = edition
            self.file = url
            openingPosition = book.primaryPosition
            self.book = book
            bookmarks = snapshot.bookmarks.filter { $0.bookID == bookID }
        } catch {
            if expected == cloud.libraryRevision, request == loadID, !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    private func closeReader() {
        loadID = UUID()
        book = nil
        file = nil
        edition = nil
        loadedRevision = nil
        readingLease = nil
        positionBasis = .init()
        openingPosition = nil
        pendingResume = nil
    }

    private func updateLocation(_ location: ReaderLocation, _ end: Bool, _ userNavigation: Bool) {
        lastPosition = location
        onViewportLocation?(location)
        guard userNavigation, canWritePosition?() ?? isActive, let expected = loadedRevision, let book,
              expected == cloud.libraryRevision else { return }
        openingPosition = nil
        let library = library
        let basis = positionBasis
        let status = ReaderStatusObservation(manualRevision: book.manualStatusRevision)
        let session = loadID
        positionWriter.schedule(bookID: bookID, location: location, basis: basis, statusObservation: status) {
            guard expected == cloud.libraryRevision else { return }
            do {
                let saved = try await library.savePosition(location, for: bookID, reachedEnd: end,
                                                           expectedGeneration: book.generation.number, from: basis,
                                                           observingStatus: status)
                guard expected == cloud.libraryRevision, let saved else { return }
                if session == loadID, basis == positionBasis {
                    positionBasis = .init(current: saved)
                }
                notify()
            } catch is CancellationError {
            } catch {
                if expected == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    private func addBookmark() {
        guard let location = lastPosition, let book else { return }
        let title: String
        if let index = location.pageIndex {
            title = String(localized: "Page \(index + 1)")
        } else if let quote = location.quote, !quote.isEmpty {
            title = String(quote.prefix(70))
        } else {
            title = String(localized: "Reading Position")
        }
        let bookmark = ReaderBookmark(bookID: bookID, location: location, title: title,
                                      libraryGeneration: book.libraryGeneration)
        Task {
            do {
                try await library.addBookmark(bookmark)
                bookmarks.append(bookmark)
                notify()
            } catch { self.error = error.localizedDescription }
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        cloud.requestSync()
    }
}
