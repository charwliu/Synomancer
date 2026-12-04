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
    var editionSwitch: UUID? = nil
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerTabBar) private var tabBar
    @State private var book: ReaderBook?
    @State private var edition: ReaderDerivedEPUB?
    @State private var file: URL?
    @State private var bookmarks: [ReaderBookmark] = []
    @State private var lastPosition: ReaderLocation?
    @State private var positionBasis = ReaderPositionBasis()
    @State private var positionBranch = UUID()
    @State private var openingPosition: ReaderPositionCandidate?
    @State private var pendingResume: PendingResume?
    @State private var error: String?
    @State private var editionError: String?
    @State private var switchingEdition = false
    @State private var jump: ReaderBookmark?
    @State private var library = ReaderLibrary.shared
    @State private var cloud = ReaderCloudController.shared
    @State private var loadedRevision: UUID?
    @State private var loadID = UUID()
    @State private var readingLease: ReaderReadingLease?
    @State private var nativeReflow = false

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
                    let editionID = edition?.id
                    Group {
                        if nativeReflow {
                            reflow(file: file, book: book, editionID: editionID,
                                   session: ReaderEPUBSession(library: library, readingLease: readingLease))
                        } else {
                            reflow(file: file, book: book, editionID: editionID,
                                   session: ReaderWebSession(library: library, readingLease: readingLease))
                        }
                    }.id(editionID ?? book.generation.key)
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
        .onChange(of: editionSwitch) { _, request in
            if request != nil { Task { await load(keepingEdition: true) } }
        }
        .alert("Could Not Switch Reading Edition", isPresented: Binding(
            get: { editionError != nil }, set: { if !$0 { editionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(editionError ?? "")
        }
        .onDisappear { closeReader() }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            if loadedRevision == nil, error != nil {
                Task { await load() }
                return
            }
            guard loadedRevision == cloud.libraryRevision else { return }
            let expected = cloud.libraryRevision
            let request = loadID
            Task {
                do {
                    let state = try await library.readingState(for: bookID)
                    guard expected == cloud.libraryRevision, request == loadID else { return }
                    if let state {
                        if book?.generation != state.book.generation {
                            await load()
                            return
                        }
                        book = state.book
                        bookmarks = state.bookmarks
                    } else {
                        closeReader()
                        error = ReaderFailure.missingBook.localizedDescription
                    }
                } catch {
                    if expected == cloud.libraryRevision, request == loadID { self.error = error.localizedDescription }
                }
            }
        }
    }

    private func reflow<Session: ReaderReflowSession>(file: URL, book: ReaderBook, editionID: String?, session: Session) -> some View {
        ReaderReflowBookView(file: file, book: book, jump: jump, session: session, edition: edition,
                             initialPosition: initialLocation, onLocation: { location, end, read in
            guard self.book?.generation == book.generation, self.edition?.id == editionID else { return }
            updateLocation(location, end, read)
        }, bookmarkPanel: bookmarkPanel, resumeRequest: pendingResume?.request, onPositionRestored: {
            guard self.book?.generation == book.generation, self.edition?.id == editionID else { return }
            confirmOpeningPosition()
        }, onResume: didResumePosition)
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
        let switchEdition: (() -> Void)? = if let book, book.format == .azw3, book.epubRevisionID != edition?.id {
            { Task { await load(keepingEdition: true) } }
        } else { nil }
        return ReaderBookToolbar(continueLatest: resumeLatest, continueOther: resumeAlternate,
                                 canBookmark: lastPosition != nil, addBookmark: addBookmark,
                                 switchEdition: switchEdition, switchingEdition: switchingEdition)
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
        beginPositionBranch(.init(current: openingPosition))
        self.openingPosition = nil
    }

    private func didResumePosition(_ id: UUID, _ location: ReaderLocation?, _ reachedEnd: Bool) {
        guard let pendingResume, pendingResume.request.id == id else { return }
        self.pendingResume = nil
        guard let location else { return }
        beginPositionBranch(pendingResume.basis)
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

    private func load(keepingEdition: Bool = false) async {
        let expected = cloud.libraryRevision
        let keepOpen = keepingEdition && loadedRevision == expected && book?.format == .azw3
        if !keepOpen { closeReader() }
        let request = UUID()
        loadID = request
        error = nil
        editionError = nil
        switchingEdition = keepOpen
        func isCurrentLoad() -> Bool {
            expected == cloud.libraryRevision && request == loadID && !Task.isCancelled
        }
        defer {
            if request == loadID { switchingEdition = false }
        }
        do {
            await positionWriter.flush(bookID: bookID)
            guard isCurrentLoad() else { return }
            let resolvedLibrary = try await ReaderLibrary.shared.currentLibrary()
            var state = try await resolvedLibrary.readingState(for: bookID)
            while isCurrentLoad() {
                guard let target = state?.book else {
                    closeReader()
                    error = ReaderFailure.missingBook.localizedDescription
                    return
                }
                let result: Result<(URL, ReaderDerivedEPUB?, ReaderReadingLease), Error>
                do {
                    let lease = try await resolvedLibrary.acquireReadingLease(for: target.generation)
                    if let id = target.epubRevisionID {
                        guard let derived = try await resolvedLibrary.derivedEPUB(id, for: target.generation)
                        else { throw ReaderFailure.cloudFileNotReady }
                        let url = try await cloud.file(for: derived, library: resolvedLibrary, account: expected)
                        result = .success((url, derived, lease))
                    } else {
                        let url = try await cloud.file(for: target, library: resolvedLibrary, account: expected)
                        result = .success((url, nil, lease))
                    }
                } catch {
                    result = .failure(error)
                }
                guard isCurrentLoad() else { return }
                // The old edition can still be read while the selected file downloads.
                if keepOpen { await positionWriter.flush(bookID: bookID) }
                state = try await resolvedLibrary.readingState(for: bookID)
                guard isCurrentLoad() else { return }
                guard let state, state.book.generation == target.generation,
                      state.book.epubRevisionID == target.epubRevisionID else { continue }
                let (url, edition, lease) = try result.get()
                if book?.generation != state.book.generation || self.edition?.id != edition?.id || file != url {
                    let format = edition == nil ? state.book.format : .epub
                    let native = await ReaderEPUBSession.canOpenNative(file: url, format: format)
                    guard isCurrentLoad() else { return }
                    nativeReflow = native
                    resetNavigation()
                    openingPosition = state.book.primaryPosition
                }
                library = resolvedLibrary
                loadedRevision = expected
                readingLease = lease
                self.edition = edition
                file = url
                book = state.book
                bookmarks = state.bookmarks
                return
            }
        } catch {
            guard isCurrentLoad() else { return }
            if keepOpen { editionError = error.localizedDescription }
            else { self.error = error.localizedDescription }
        }
    }

    private func closeReader() {
        loadID = UUID()
        book = nil
        file = nil
        edition = nil
        loadedRevision = nil
        readingLease = nil
        nativeReflow = false
        bookmarks = []
        switchingEdition = false
        editionError = nil
        resetNavigation()
    }

    private func resetNavigation() {
        lastPosition = nil
        jump = nil
        beginPositionBranch(.init())
        openingPosition = nil
        pendingResume = nil
    }

    private func beginPositionBranch(_ basis: ReaderPositionBasis) {
        positionBranch = UUID()
        positionBasis = basis
    }

    private func updateLocation(_ location: ReaderLocation, _ end: Bool, _ userNavigation: Bool) {
        lastPosition = location
        onViewportLocation?(location)
        guard userNavigation, canWritePosition?() ?? isActive, let expected = loadedRevision, let book,
              expected == cloud.libraryRevision else { return }
        openingPosition = nil
        let library = library
        let submittedBasis = positionBasis
        let branch = positionBranch
        let status = ReaderStatusObservation(manualRevision: book.manualStatusRevision)
        let session = loadID
        let readingEditionID = book.format == .azw3 ? edition?.id ?? book.id : nil
        positionWriter.schedule(bookID: bookID, location: location, basis: submittedBasis,
                                statusObservation: status, reachedEnd: end) {
            guard expected == cloud.libraryRevision else { return }
            let basis = session == loadID && branch == positionBranch ? positionBasis : submittedBasis
            do {
                let saved = try await library.savePosition(location, for: bookID, reachedEnd: end,
                                                           expectedGeneration: book.generation.number, from: basis,
                                                           observingStatus: status, readingEditionID: readingEditionID)
                guard expected == cloud.libraryRevision, let saved else { return }
                if session == loadID, branch == positionBranch {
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
