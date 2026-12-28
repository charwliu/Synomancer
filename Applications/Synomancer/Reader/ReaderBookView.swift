import OSLog
#if canImport(PDFViewer)
import PDFRenderer
import PDFViewer
#endif
import SwiftUI

struct ReaderHandoffRequest: Identifiable {
    let id = UUID()
    let payload: ReaderHandoff
    let account: UUID
}

@MainActor @Observable
final class ReaderHandoffInbox {
    var pending: ReaderHandoffRequest?
}

extension EnvironmentValues {
    @Entry var readerHandoffInbox: ReaderHandoffInbox?
}

/// Both loading stages request a single cover in the reader window's coordinate space.
struct ReaderOpeningCoverPreference: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let requested = nextValue()
        value = value || requested
    }
}

struct ReaderBookView: View {
    private struct PendingResume {
        let request: ReaderPositionRequest
        let basis: ReaderPositionBasis
    }

    let bookID: String
    let positionWriter: ReaderReadingPositionWriter
    // The route knows the format before the catalog, file or reading session is ready.
    var openingTab: ReaderTabs.Book? = nil
    var initialLocation: ReaderLocation? = nil
    var translationSource: TranslationSource? = nil
    var canWritePosition: (() -> Bool)? = nil
    var onViewportLocation: ((ReaderLocation) -> Void)? = nil
    var editionSwitch: UUID? = nil
    var direct: ReaderDirectBook? = nil
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerTabBar) private var tabBar
    @Environment(\.readerControls) private var controls
    @State private var book: ReaderBook?
    @State private var edition: ReaderDerivedEPUB?
    @State private var file: URL?
    @State private var catalogPreview: ReaderLibrary.ReadingPreview?
    @State private var catalogUpdate = UUID()
    @State private var reflowSidebar: ReaderSidebarSection?
    @State private var bookmarkList = ReaderBookmarkList([])
    private var bookmarks: [ReaderBookmark] {
        get { bookmarkList.items }
        nonmutating set { bookmarkList = ReaderBookmarkList(newValue) }
    }
    @State private var bookmarkToRename: String?
    @State private var selectedBookmark: String?
    @State private var changingBookmark = false
    @State private var bookmarkFeedback: ReaderBookmarkFeedback?
    @Environment(\.readerHandoffInbox) private var handoffInbox
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.appearsActive) private var windowActive
    #endif
    @State private var handoffStart: ReaderLocation?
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
    #if canImport(PDFViewer)
    @Environment(\.dismiss) private var dismiss
    @Environment(\.saveReaderNoteExcerpt) private var saveReaderNoteExcerpt
    @AppStorage("reader.pdf.independentDisplayMode") private var pdfMode = PDFDisplayMode.singlePageContinuous
    @AppStorage("reader.pdf.showsFirstPageAlone") private var pdfCover = false
    @AppStorage("reader.pdf.drawingBackend") private var drawingBackend = PDFDrawingBackend.quartz
    @AppStorage("reader.pdf.openIndependentCopy") private var opensIndependently = true
    @State private var independentBook: ReaderBook?
    @State private var independentPages: ReaderPDFPageOrder?
    @State private var showPDFBookmarks = false
    #endif
    @State private var readingLease: ReaderReadingLease?

    private var positionKey: String { direct?.id ?? bookID }

    private var outgoingReading: ReaderHandoff? {
        #if os(macOS)
        guard windowActive else { return nil }
        #else
        guard UIDevice.current.userInterfaceIdiom == .pad else { return nil }
        #endif
        guard isActive, scenePhase == .active, handoffInbox != nil, translationSource == nil,
              loadedRevision == cloud.libraryRevision, file != nil, let book, let lastPosition else { return nil }
        return ReaderHandoff(book: book, location: lastPosition)
    }

    private func takeHandoff(for book: ReaderBook) -> ReaderLocation? {
        guard isActive, translationSource == nil, direct == nil, let request = handoffInbox?.pending,
              request.account == cloud.libraryRevision, request.payload.generation.bookID == book.id else { return nil }
        handoffInbox?.pending = nil
        guard request.payload.matches(book) else {
            error = ReaderFailure.externalBookChanged.localizedDescription
            return nil
        }
        ReaderHandoff.log.notice("Reader accepted reading position")
        return request.payload.location
    }

    #if canImport(PDFViewer)
    private func independentIndex(_ location: ReaderLocation?) -> Int? {
        guard let location else { return nil }
        if let independentPages { return independentPages.index(for: location) }
        return ReaderPDFAnchor.pageID(for: location).flatMap(ReaderPDFAnchor.originalIndex(of:))
    }

    private func excerptHandler(book: ReaderBook, file: URL) -> PDFViewer.Excerpt? {
        guard isActive, translationSource == nil, direct == nil, let saveReaderNoteExcerpt else { return nil }
        let session = loadID
        let store = library
        let account = cloud.libraryRevision
        return { document, selection, pages, inbox in
            let draft = try await store.independentPDFExcerpt(book: book, original: file, live: document,
                                                             selection: selection, sourcePages: pages)
            try Task.checkCancellation()
            guard session == loadID, account == cloud.libraryRevision, independentBook?.generation == book.generation,
                  independentBook?.pdfRevisionID == book.pdfRevisionID else { throw ReaderFailure.pdfRevisionChanged }
            saveReaderNoteExcerpt((draft, nil, inbox))
        }
    }

    private var independentNavigation: PDFViewerNavigation {
        let resume = pendingResume?.request
        let destination = resume?.location ?? jump?.location
        let target = independentIndex(destination)
        let opening = handoffStart ?? initialLocation ?? independentBook?.location
        func point(_ location: ReaderLocation?) -> CGPoint? {
            guard independentIndex(location) != nil, let value = location?.pdfPagePoint,
                  (0...4).contains(value.displayBox), value.x.isFinite, value.y.isFinite else { return nil }
            return CGPoint(x: value.x, y: value.y)
        }
        let session = loadID
        return PDFViewerNavigation(request: resume?.id.uuidString ?? jump?.id, page: target.map { $0 + 1 },
                                   initialPoint: point(opening), targetPoint: point(destination),
                                   bookmarks: { showPDFBookmarks = true }) { page, count, user, request, visible in
            guard session == loadID, let opened = independentBook else { return }
            if request != nil, request == jump?.id { jump = nil }
            let active = opened.pdfRevisionID == book?.pdfRevisionID
            guard active, let page, page > 0, page <= count,
                  independentPages == nil || independentPages?.ids.count == count else {
                if let request, request == resume?.id.uuidString, let resume { didResumePosition(resume.id, nil, false) }
                if request == nil || !active { lastPosition = nil }
                return
            }
            let id = independentPages?.ids[page - 1] ?? ReaderPDFAnchor.originalID(at: page - 1)
            let saved = request == nil ? opening : destination
            let anchor = visible.map { value -> ReaderPDFPagePoint in
                if let previous = saved?.pdfPagePoint, independentIndex(saved) == page - 1,
                   point(saved) == value { return previous }
                // PDFDisplayBox.cropBox is persisted as 1 in the library schema.
                return .init(x: value.x, y: value.y, displayBox: 1)
            }
            let location = ReaderLocation(pageIndex: page - 1, pdfPageID: id,
                                          progression: Double(page) / Double(count), pdfPagePoint: anchor)
            if let resume, request == resume.id.uuidString {
                didResumePosition(resume.id, location, page == count)
            } else {
                if !user { didRestorePDFPosition(location) }
                updateLocation(location, page == count, user)
            }
        }
    }
    #endif

    @ViewBuilder private func pdfReader(file: URL, book: ReaderBook) -> some View {
        #if canImport(PDFViewer)
        // Library notifications may change the selected revision while a
        // document is dirty. Keep reads and writes bound to the opened edition.
        if let book = independentBook {
            let location = handoffStart ?? initialLocation ?? book.location
            let index = independentIndex(location) ?? independentPages.map {
                ReaderPDFAnchor.nearbyIndex(in: $0.ids, location: location)
            } ?? 0
            let store = library
            let preview = translationSource != nil
            let access = PDFViewerFileAccess(snapshot: {
                if preview {
                    let (bytes, prefix) = try await store.independentPDFEdition(book: book, original: file)
                    return .init(data: bytes, prefix: prefix, diskLength: bytes.count, readOnly: true, write: nil)
                }
                let snapshot = try await store.independentPDFSnapshot(book: book, original: file)
                guard let state = snapshot.state else {
                    return .init(data: snapshot.data, prefix: snapshot.prefix, diskLength: snapshot.diskLength,
                        warning: String(appLocalized: "Some library annotations could not be loaded. Save a copy to keep file edits."),
                        write: nil)
                }
                return .init(data: snapshot.data, prefix: snapshot.prefix, diskLength: snapshot.diskLength,
                             synchronize: { data in
                    let changes = try await store.updateLibraryAnnotations(from: data, book: book, original: file, state: state)
                    if changes > 0 {
                        await MainActor.run {
                            NotificationCenter.default.post(name: .readerPDFEditsChanged, object: book.id)
                            if !store.opensExternalFile {
                                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                                ReaderCloudController.shared.requestSync()
                            }
                        }
                    }
                    return changes
                }) { baseline, edited, pages in
                    _ = try await store.saveReadingPDF(edited, book: book, revisionID: book.pdfRevisionID, pageCount: pages,
                                                       replacing: baseline, annotations: state)
                }
            })
            let viewer = PDFViewer(file: file, initialPage: index + 1, access: access, navigation: independentNavigation,
                      recognize: ReaderPDFRecognition.recognizeForViewer) { _ in
                if preview { dismiss() } else { independentBook = nil }
            }.drawingBackend($drawingBackend)
                .displayMode($pdfMode).displaysAsBook($pdfCover)
                .savingExcerpts(excerptHandler(book: book, file: file))
            let configured = preview ? viewer : viewer.switchingReaderOnClose()
            #if os(macOS)
            let narrated = ReaderNarratedPDF(viewer: configured.printCommand(\.readerPrint, active: isActive))
            #else
            let narrated = ReaderNarratedPDF(viewer: configured)
            #endif
            VStack(spacing: 0) {
                if !preview, let tabBar, controls?.hidden != true {
                    #if os(iOS)
                    if !tabBar.showsLibraryTab {
                        ReaderPublicationExitButton(tabBar: tabBar)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
                    }
                    #endif
                    tabBar
                }
                narrated.id(book.generation)
            }
            .sheet(isPresented: $showPDFBookmarks) {
                VStack {
                    HStack {
                        Button("Add Bookmark") { addBookmark() }.disabled(lastPosition == nil || changingBookmark)
                        Spacer()
                        Button("Done") { showPDFBookmarks = false }
                    }
                    bookmarkPanel.content(afterSelection: { showPDFBookmarks = false }, pageOrder: independentPages?.indices)
                }.padding().frame(minWidth: 280, minHeight: 320)
            }
        } else {
            libraryPDF(file: file, book: book)
        }
        #else
        libraryPDF(file: file, book: book)
        #endif
    }

    private func libraryPDF(file: URL, book: ReaderBook) -> some View {
        ReaderPDFView(
            file: file, book: book, jump: jump, library: library,
            onLocation: updateLocation, initialLocation: handoffStart ?? initialLocation, bookmarkPanel: bookmarkPanel,
            readingLease: readingLease, resumeRequest: pendingResume?.request,
            onPositionRestored: didRestorePDFPosition, onResume: didResumePosition,
            onAddBookmark: { addBookmark(at: $0, chapterTitle: $1, renameAfterAdding: $2) })
        .id(book.generation)
    }

    var body: some View {
        VStack(spacing: 0) {
            if loadedRevision == cloud.libraryRevision, let book, let file {
                if book.format == .pdf {
                    pdfReader(file: file, book: book)
                } else {
                    let editionID = edition?.id
                    reflow(file: file, book: book, editionID: editionID)
                        .id(editionID ?? book.generation.key)
                }
            } else if let openingTab, openingTab.format == .epub, ReaderPresentation.usesFullReader {
                catalogReader(loadedRevision == cloud.libraryRevision ? catalogPreview : nil, epubTitle: openingTab.title)
                    .environment(\.colorScheme, .light)
            } else if loadedRevision == cloud.libraryRevision, let catalogPreview {
                catalogReader(catalogPreview)
            } else {
                if let tabBar, controls?.hidden != true {
                    #if os(iOS)
                    if !tabBar.showsLibraryTab {
                        ReaderPublicationExitButton(tabBar: tabBar)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                    }
                    #endif
                    tabBar
                }
                openingBook
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlayPreferenceValue(ReaderOpeningCoverPreference.self) { requested in
            if requested, let cover = openingCover {
                ReaderShelfCover(title: cover.title, author: cover.author, format: cover.format,
                                 coverPreview: cover.coverPreview)
                    .frame(maxWidth: 440, maxHeight: 600)
                    .padding(32)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Opening Book")
                    .accessibilityValue(Text(verbatim: cover.title))
                    .transition(.identity)
                    .transaction { $0.animation = nil }
            }
        }
        .environment(\.readerBookToolbar, bookToolbar)
        .userActivity(ReaderHandoff.activityType, element: outgoingReading) { payload, activity in
            payload.publish(to: activity)
        }
        .onChange(of: isActive ? handoffInbox?.pending?.id : nil, initial: true) {
            guard let book, file != nil, loadedRevision == cloud.libraryRevision,
                  let location = takeHandoff(for: book) else { return }
            pendingResume = .init(request: .init(location: location), basis: positionBasis)
        }
        .task(id: cloud.libraryRevision) { await load() }
        .task(id: bookmarkFeedback) {
            guard let feedback = bookmarkFeedback else { return }
            do { try await ContinuousClock().sleep(until: feedback.shownAt.advanced(by: .seconds(2))) }
            catch { return }
            if bookmarkFeedback == feedback { bookmarkFeedback = nil }
        }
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
            if file == nil, error != nil {
                Task { await load() }
                return
            }
            guard loadedRevision == cloud.libraryRevision else { return }
            let expected = cloud.libraryRevision
            let request = loadID
            Task {
                if file == nil {
                    await refreshCatalogPreview(account: expected, request: request)
                    return
                }
                do {
                    let state = try await library.readingState(for: bookID)
                    guard expected == cloud.libraryRevision, request == loadID else { return }
                    if let state {
                        if book?.generation != state.book.generation {
                            await load()
                            return
                        }
                        #if canImport(PDFViewer)
                        if let opened = independentBook, opened.pdfRevisionID != state.book.pdfRevisionID {
                            lastPosition = nil
                        }
                        #endif
                        book = state.book
                        if bookmarks != state.bookmarks { bookmarks = state.bookmarks }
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

    private var openingCover: ReaderBook? {
        let preview = loadedRevision == cloud.libraryRevision ? catalogPreview?.book : nil
        let prepared = loadedRevision == cloud.libraryRevision ? book : nil
        let source = direct?.book ?? translationSource?.book
        guard let candidate = source ?? preview ?? prepared, candidate.format == .epub else { return nil }
        if let prepared, prepared.generation != candidate.generation { return prepared }
        return candidate
    }

    private var openingBook: some View {
        Group {
            if let error {
                ContentUnavailableView {
                    Label("Could Not Open Book", systemImage: "book.closed")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else if openingCover != nil {
                Color.clear.preference(key: ReaderOpeningCoverPreference.self, value: true)
            } else {
                ProgressView("Opening Book")
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func catalogReader(_ preview: ReaderLibrary.ReadingPreview?, epubTitle: String? = nil) -> some View {
        let epub = epubTitle != nil
        return ReaderSidebarLayout(section: $reflowSidebar, sections: [.bookmarks, .annotations],
                                   publicationTitle: epubTitle, isEPUB: epub,
                                   showsPublicationNavigationButtons: !epub, showsPublicationBackButton: epub,
                                   showsPublicationTabStrip: !epub, usesFullReader: ReaderPresentation.usesFullReader) {
            openingBook
        } panel: { section, _ in
            if let preview {
                VStack(spacing: 0) {
                    if section == .annotations {
                        ReaderBookHighlightsPreview(marks: preview.marks)
                    } else {
                        ReaderBookmarkPanel(list: .init(preview.bookmarks)).content()
                    }
                    Text("Open the book to go to a saved location.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                }
            }
        } tools: {
            if preview != nil {
                ReaderSidebarToggle(section: $reflowSidebar, defaultSection: .bookmarks)
            }
        }
    }

    private func reflow(file: URL, book: ReaderBook, editionID: String?) -> some View {
        let previewMarks: [ReaderTextMark]
        if let catalogPreview, catalogPreview.book.generation == book.generation {
            previewMarks = catalogPreview.marks
        } else {
            previewMarks = []
        }
        let session = EBookSession(library: library, readingLease: readingLease)
        return ReaderReflowBookView(file: file, book: book, jump: jump, session: session, edition: edition,
                             sidebarSection: $reflowSidebar, previewMarks: previewMarks,
                             initialPosition: handoffStart ?? initialLocation, onLocation: { location, end, read in
            guard self.book?.generation == book.generation, self.edition?.id == editionID else { return }
            updateLocation(location, end, read)
        }, bookmarkPanel: bookmarkPanel, onAddBookmark: { addBookmark(at: $0, chapterTitle: $1, renameAfterAdding: $2) },
           resumeRequest: pendingResume?.request, onPositionRestored: {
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
                                 canBookmark: lastPosition != nil && !changingBookmark, addBookmark: { addBookmark() },
                                 removeBookmarks: removePageBookmarks,
                                 switchEdition: switchEdition, switchingEdition: switchingEdition,
                                 bookmarkFeedback: bookmarkFeedback)
    }

    private func resume(_ position: ReaderPositionCandidate, resolving other: ReaderPositionCandidate?) {
        pendingResume = .init(request: .init(location: position.location),
                              basis: .init(current: position, resolving: other))
    }

    private func didRestorePDFPosition(_ location: ReaderLocation) {
        guard let openingPosition, let pageID = location.pdfPageID,
              ReaderPDFAnchor.pageID(for: openingPosition.location) == pageID,
              openingPosition.location.pdfPagePoint == nil
                  || openingPosition.location.pdfPagePoint == location.pdfPagePoint else { return }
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
        ReaderBookmarkPanel(list: bookmarkList, select: { bookmark in
            jump = ReaderBookmark(bookID: bookmark.bookID, location: bookmark.location, title: bookmark.title)
        }, remove: { bookmark in
            Task {
                do {
                    try await deleteBookmarks([bookmark.id])
                } catch { self.error = error.localizedDescription }
            }
        }, removeMultiple: { ids in
            try await deleteBookmarks(ids)
        }, editingBookmark: $bookmarkToRename, selectedBookmark: $selectedBookmark, rename: { id, title in
            renameBookmark(id, title: title)
        })
    }

    private func renameBookmark(_ id: String, title: String) {
        guard let book else { return }
        let request = loadID
        Task {
            do {
                guard let updated = try await library.renameBookmark(id, in: book.generation, title: title) else { return }
                if request == loadID, let index = bookmarks.firstIndex(where: { $0.id == id }) {
                    bookmarks[index] = updated
                }
                notify()
            } catch {
                if request == loadID { self.error = error.localizedDescription }
            }
        }
    }

    private func deleteBookmarks(_ selection: Set<String>) async throws {
        let ids = selection.intersection(bookmarks.map(\.id))
        guard !ids.isEmpty else { return }
        let request = loadID
        try await library.deleteBookmarks(ids)
        if request == loadID {
            bookmarks.removeAll { ids.contains($0.id) }
            if let selectedBookmark, ids.contains(selectedBookmark) { self.selectedBookmark = nil }
            if let bookmarkToRename, ids.contains(bookmarkToRename) { self.bookmarkToRename = nil }
            bookmarkFeedback = .init(change: .removed)
        }
        notify()
    }

    private func load(keepingEdition: Bool = false) async {
        #if canImport(PDFViewer)
        let preferCopy = opensIndependently
        let prepareMetal = drawingBackend == .mvg
        if prepareMetal && openingTab?.format == .pdf { PDFMetalDocument.prewarm() }
        #endif
        let expected = cloud.libraryRevision
        let keepOpen = keepingEdition && loadedRevision == expected && book?.format == .azw3
        if !keepOpen {
            let retryingSameBook = loadedRevision == expected && file == nil
            let previousSidebar = reflowSidebar
            let previousPreview = catalogPreview
            closeReader()
            if retryingSameBook {
                reflowSidebar = previousSidebar
                catalogPreview = previousPreview
            }
        }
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
            await positionWriter.flush(bookID: positionKey)
            guard isCurrentLoad() else { return }
            let resolvedLibrary: ReaderLibrary
            if let direct { resolvedLibrary = direct.library }
            else { resolvedLibrary = try await ReaderLibrary.shared.currentLibrary() }
            guard isCurrentLoad() else { return }
            library = resolvedLibrary
            loadedRevision = expected
            if !keepOpen && translationSource == nil {
                await refreshCatalogPreview(account: expected, request: request)
                guard isCurrentLoad() else { return }
            }
            let prepared = try await resolvedLibrary.prepareReading(bookID) { [cloud] target, edition in
                #if canImport(PDFViewer)
                if prepareMetal && target.format == .pdf { PDFMetalDocument.prewarm() }
                #endif
                if resolvedLibrary.opensExternalFile { return try await resolvedLibrary.originalForReading(target) }
                if let edition { return try await cloud.file(for: edition, library: resolvedLibrary, account: expected) }
                return try await cloud.file(for: target, library: resolvedLibrary, account: expected)
            } validatePublication: { file, format in
                try await EBookSession.validateNative(file: file, format: format)
            } beforeOpening: { [positionWriter, positionKey] in
                if keepOpen { await positionWriter.flush(bookID: positionKey) }
            }
            guard isCurrentLoad() else { return }
            if let source = translationSource {
                try await source.validate()
                guard source.book.generation == prepared.book.generation,
                      source.book.epubRevisionID == prepared.book.epubRevisionID,
                      source.book.pdfRevisionID == prepared.book.pdfRevisionID,
                      source.book.epubRevisionID == prepared.edition?.id else {
                    throw ReaderFailure.externalBookChanged
                }
                guard isCurrentLoad() else { return }
            }
            #if canImport(PDFViewer)
            let independent = preferCopy && prepared.book.format == .pdf
            var revisionPages: [String]?
            if independent, let id = prepared.book.pdfRevisionID {
                guard let revision = try await resolvedLibrary.pdfRevision(id, for: prepared.book.id) else {
                    throw ReaderFailure.missingBook
                }
                guard isCurrentLoad() else { return }
                if !resolvedLibrary.opensExternalFile {
                    _ = try await cloud.file(for: revision, library: resolvedLibrary, account: expected)
                    guard isCurrentLoad() else { return }
                }
                revisionPages = revision.pages
            }
            #endif
            if book?.generation != prepared.book.generation || edition?.id != prepared.edition?.id || file != prepared.file {
                resetNavigation()
                openingPosition = prepared.book.primaryPosition
            }
            // Supply the anchor before creating either renderer, avoiding a jump from the saved page.
            if let location = takeHandoff(for: prepared.book) {
                handoffStart = location
                openingPosition = nil
                beginPositionBranch(.init(current: prepared.book.primaryPosition))
            }
            #if canImport(PDFViewer)
            // Snapshot the setting once. Changes in another tab must not close
            // a live editor. The immutable page order belongs to this revision.
            independentPages = revisionPages.map(ReaderPDFPageOrder.init)
            independentBook = independent ? prepared.book : nil
            #endif
            readingLease = prepared.lease
            edition = prepared.edition
            file = prepared.file
            book = prepared.book
            bookmarks = prepared.bookmarks
        } catch {
            guard isCurrentLoad() else { return }
            if keepOpen { editionError = error.localizedDescription }
            else { self.error = error.localizedDescription }
        }
    }

    private func refreshCatalogPreview(account: UUID, request: UUID) async {
        guard loadID == request, loadedRevision == account, cloud.libraryRevision == account, file == nil else { return }
        let update = UUID()
        catalogUpdate = update
        do {
            let preview = try await library.readingPreview(for: bookID)
            guard !Task.isCancelled, catalogUpdate == update, loadID == request,
                  cloud.libraryRevision == account, file == nil else { return }
            catalogPreview = preview
        } catch {
            // Opening the publication reports failures from the same catalog.
        }
    }

    private func closeReader() {
        #if canImport(PDFViewer)
        independentBook = nil
        independentPages = nil
        showPDFBookmarks = false
        #endif
        loadID = UUID()
        book = nil
        file = nil
        edition = nil
        catalogPreview = nil
        reflowSidebar = nil
        loadedRevision = nil
        readingLease = nil
        bookmarks = []
        bookmarkFeedback = nil
        switchingEdition = false
        editionError = nil
        resetNavigation()
    }

    private func resetNavigation() {
        handoffStart = nil
        lastPosition = nil
        jump = nil
        bookmarkToRename = nil
        selectedBookmark = nil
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
        if isActive && userNavigation && controls?.hidden == false { controls?.recordActivity() }
        guard userNavigation, canWritePosition?() ?? isActive, let expected = loadedRevision, let book,
              expected == cloud.libraryRevision else { return }
        openingPosition = nil
        let library = library
        let submittedBasis = positionBasis
        let branch = positionBranch
        let status = ReaderStatusObservation(manualRevision: book.manualStatusRevision)
        let session = loadID
        let readingEditionID = book.format == .azw3 ? edition?.id ?? book.id : nil
        positionWriter.schedule(bookID: positionKey, location: location, basis: submittedBasis,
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

    private func addBookmark(at visibleLocation: ReaderLocation? = nil, chapterTitle: String? = nil,
                             renameAfterAdding: Bool = false) {
        guard !changingBookmark, let location = visibleLocation ?? lastPosition, let book else { return }
        let title: String
        if let chapterTitle = chapterTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !chapterTitle.isEmpty {
            title = chapterTitle
        } else if let index = location.pageIndex {
            title = String(appLocalized: "Page \(index + 1)")
        } else if let quote = location.quote, !quote.isEmpty {
            title = String(quote.prefix(70))
        } else {
            title = String(appLocalized: "Reading Position")
        }
        let bookmark = ReaderBookmark(bookID: bookID, location: location, title: title,
                                      libraryGeneration: book.libraryGeneration)
        let request = loadID
        changingBookmark = true
        Task {
            defer { changingBookmark = false }
            do {
                try await library.addBookmark(bookmark)
                if request == loadID {
                    if !bookmarks.contains(where: { $0.id == bookmark.id }) { bookmarks.append(bookmark) }
                    if renameAfterAdding {
                        selectedBookmark = bookmark.id
                        bookmarkToRename = bookmark.id
                    }
                    bookmarkFeedback = .init(change: .added)
                }
                notify()
            } catch {
                if request == loadID { self.error = error.localizedDescription }
            }
        }
    }

    private func removePageBookmarks(_ ids: Set<String>) {
        guard !changingBookmark else { return }
        let request = loadID
        changingBookmark = true
        Task {
            defer { changingBookmark = false }
            guard request == loadID else { return }
            do {
                try await deleteBookmarks(ids)
            } catch {
                if request == loadID { self.error = error.localizedDescription }
            }
        }
    }

    private func notify() {
        guard direct == nil else { return }
        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
        cloud.requestSync()
    }
}

// Use a separate reader instance so checking a passage never advances reading progress.
struct TranslationPassageButtons: View {
    let job: BookTranslation
    let blocks: [BookTranslation.Block]
    let block: BookTranslation.Block
    let scope: UUID
    @State private var selected: BookTranslation.Block?

    var body: some View {
        HStack {
            Button("定位原文") { selected = block }
            if block.structure?.kind == .caption, let refs = block.structure?.references,
               refs.count == 1, let target = refs.first?.target, blocks.indices.contains(target),
               blocks[target].structure?.kind == .figure {
                Button("定位原图") { selected = blocks[target] }
            } else if let refs = block.structure?.references, !refs.isEmpty {
                Menu("书内引用（\(refs.count)）") {
                    ForEach(refs.indices, id: \.self) { index in
                        let ref = refs[index]
                        if blocks.indices.contains(ref.target) {
                            let target = blocks[ref.target]
                            Button {
                                selected = target
                            } label: {
                                Text(verbatim: (ref.footnote ? "脚注" : "引用") +
                                    " · 第 \(target.unit + 1) 节 · " + String(target.draftText.prefix(30)))
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.borderless)
        .sheet(item: $selected) { target in
            TranslationPassageReader(job: job, block: target, scope: scope)
        }
    }
}

private struct TranslationPassageReader: View {
    let job: BookTranslation
    let block: BookTranslation.Block
    let scope: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var writer = ReaderReadingPositionWriter()
    @State private var passage: (TranslationSource, ReaderLocation)?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("底本 · 第 \(block.unit + 1) 页或节 · 第 \(block.id + 1) 段").bold()
                Spacer()
                Button("返回译稿") { dismiss() }
            }
            .padding(.horizontal)
            if let (input, location) = passage {
                Text(verbatim: block.draftText).lineLimit(4).textSelection(.enabled).padding(.horizontal)
                ReaderBookView(bookID: job.config.book, positionWriter: writer, initialLocation: location,
                               translationSource: input, canWritePosition: { false })
            } else if let failure {
                Text(verbatim: failure).foregroundStyle(.secondary).padding()
            } else {
                ProgressView("正在核对底本…").padding()
            }
        }
        .padding(.vertical)
        #if os(macOS)
        .frame(width: 820, height: 620)
        #endif
        .task {
            do {
                let input = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
                guard input.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
                let location = try await input.location(for: block)
                passage = (input, location)
            } catch { failure = error.localizedDescription }
        }
    }
}

extension View {
    // Direct files use their own reading library. Only their pane opts out of
    // catalog actions, so a library PDF beside them keeps its normal services.
    @ViewBuilder
    func readerDocumentScope(direct: ReaderDirectBook?) -> some View {
        if direct != nil {
            self
                .environment(\.readerPDFRevisionWrites, nil)
                .environment(\.readerBookAI, nil)
                .environment(\.saveReaderNoteExcerpt, nil)
                .environment(\.readerAINoteCitationRequest, nil)
        } else {
            self
        }
    }
}
