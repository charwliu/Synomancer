import SwiftUI
#if os(macOS)
import CoreServices
#elseif os(iOS)
import UIKit
#endif

struct ReaderReflowBookView: View {
    let edition: ReaderDerivedEPUB?
    let file: URL
    let book: ReaderBook
    let jump: ReaderBookmark?
    let initialPosition: ReaderLocation?
    let onLocation: (ReaderLocation, Bool, Bool) -> Void
    let bookmarkPanel: ReaderBookmarkPanel?
    let onAddBookmark: ((ReaderLocation) -> Void)?
    let resumeRequest: ReaderPositionRequest?
    let onPositionRestored: (() -> Void)?
    let onResume: ((UUID, ReaderLocation?, Bool) -> Void)?
    let previewMarks: [ReaderTextMark]
    @State private var session: ReaderEPUBSession
    @Binding var sidebarSection: ReaderSidebarSection?
    @State private var query = ""
    @State private var appearance = ReaderWebAppearance()
    @State private var showingAppearance = false
    @State private var showingOriginalPages = false
    @FocusState private var searchFocused: Bool
    @State private var commandOwner = UUID()
    @State private var editingNote = false
    @State private var noteText = ""
    @State private var noteTarget: ReaderTextMark?
    @State private var editingExistingNote = false
    @State private var lookup: ReaderDictionaryTerm?
    @State private var preparingNotes = false
    @State private var exportingNotes = false
    @State private var notesExport: ReaderMarkdownNotes?
    @State private var exportError: String?
    @State private var excerptError: String?
    @Environment(\.openURL) private var openURL
    @Environment(\.readerTabIsActive) private var isTabActive
    @Environment(\.readerAINoteCitationRequest) private var noteCitationRequest
    @Environment(\.saveReaderNoteExcerpt) private var saveReaderNoteExcerpt
    @State private var handledNoteCitation: UUID?
    @Environment(\.readerControls) private var controls
    @Environment(\.readerBookToolbar) private var bookToolbar
    #if os(macOS)
    @Environment(\.appearsActive) private var windowAppearsActive
    @State private var hoveringReadingViewport = false
    @State private var hoveringProgressEdge = false
    @State private var interactingWithProgress = false
    @State private var readingHeight: CGFloat = 0
    #endif

    init(file: URL, book: ReaderBook, jump: ReaderBookmark?, session: ReaderEPUBSession, edition: ReaderDerivedEPUB? = nil,
         sidebarSection: Binding<ReaderSidebarSection?>, previewMarks: [ReaderTextMark],
         initialPosition: ReaderLocation? = nil,
         onLocation: @escaping (ReaderLocation, Bool, Bool) -> Void, bookmarkPanel: ReaderBookmarkPanel? = nil,
         onAddBookmark: ((ReaderLocation) -> Void)? = nil,
         resumeRequest: ReaderPositionRequest? = nil,
         onPositionRestored: (() -> Void)? = nil, onResume: ((UUID, ReaderLocation?, Bool) -> Void)? = nil) {
        self.edition = edition
        self.file = file
        self.book = book
        self.jump = jump
        self.initialPosition = initialPosition
        self.onLocation = onLocation
        self.bookmarkPanel = bookmarkPanel
        self.onAddBookmark = onAddBookmark
        self.resumeRequest = resumeRequest
        self.onPositionRestored = onPositionRestored
        self.onResume = onResume
        self.previewMarks = previewMarks
        _sidebarSection = sidebarSection
        _session = State(initialValue: session)
    }

    private var bookCommands: ReaderCommandActions? {
        guard isTabActive, session.ready, session.error == nil else { return nil }
        var actions = ReaderCommandActions(owner: commandOwner, exportTitle: "Export Notes as Markdown")
        actions.find = showSearch
        if session.canGoBack { actions.back = { session.navigate("back") } }
        if session.canGoForward { actions.forward = { session.navigate("forward") } }
        if !session.pages.isEmpty {
            actions.goToPage = {
                showingOriginalPages = true
                sidebarSection = .contents
            }
        }
        if session.selectedLocation != nil { actions.highlight = { session.addTextMark(color: .yellow) } }
        if !session.marks.isEmpty && !preparingNotes { actions.export = { preparingNotes = true } }
        return actions
    }

    private var aiPanel: ReaderBookAIPanel {
        var panel = ReaderBookAIPanel(book: book, revisionID: edition?.id, readSelection: {
            guard isTabActive else { return nil }
            return await session.aiSelectionPassage()
        }, readCurrentText: {
            guard isTabActive else { return nil }
            return session.aiCurrentText()
        }, openCitation: { target in
            guard isTabActive else { return false }
            return await session.openAICitation(target)
        })
        panel.readBookPassages = { question in try await aiBookPassages(for: question) }
        panel.readSummarySource = {
            guard isTabActive, let source = session.aiSummarySource() else { throw ReaderAIBookSummary.Failure.noReadableText }
            return source
        }
        return panel
    }

    private var readerAndSidebar: some View {
        let sections: [ReaderSidebarSection] = bookmarkPanel == nil ? [.contents, .annotations, .ai]
            : [.contents, .bookmarks, .annotations, .ai]
        let layout = ReaderSidebarLayout(section: $sidebarSection, sections: sections,
                                         publicationTitle: book.title, publicationTheme: appearance.theme,
                                         publicationPosition: publicationNavigatorPosition,
                                         publicationDeletion: publicationDeletion,
                                         spreadChapterTitle: spreadChapterTitle,
                                         publicationReadingStatus: publicationReadingStatus) {
            readingContent
        } panel: { section, didNavigate in
            sidebarContent(section, didNavigate: didNavigate)
        } tools: {
            readerToolbar
        }
        return layout
        #if os(iOS)
        .modifier(ReaderIdleImmersion(enabled: UIDevice.current.userInterfaceIdiom == .pad && isTabActive && session.ready
            && session.error == nil && sidebarSection == nil && !showingAppearance && !editingNote
            && lookup == nil && session.selectedLocation == nil && !exportingNotes
            && exportError == nil && excerptError == nil))
        #endif
        #if os(macOS)
        .modifier(ReaderEbookImmersiveTitlebar(enabled: isTabActive && controls?.hidden == true,
                                              title: book.title, paper: ebookPaperColors.paper,
                                              ink: ebookPaperColors.ink, showsOnlyBookmark: book.format == .epub,
                                              isReady: session.ready,
                                              hasBookmarksPanel: bookmarkPanel != nil,
                                              section: $sidebarSection, showingAppearance: $showingAppearance,
                                              search: toggleSearch, appearanceMenu: { appearanceMenu }))
        #endif
        .accessibilityAction(named: Text("Show or Hide Reading Controls")) {
            if isTabActive { controls?.toggle() }
        }
        .preference(key: ReaderBookCommandsPreference.self, value: bookCommands)
    }

    @ViewBuilder
    private func sidebarContent(_ section: ReaderSidebarSection, didNavigate: @escaping () -> Void) -> some View {
        switch section {
        case .contents: contents(didNavigate: didNavigate)
        case .bookmarks:
            if let bookmarkPanel {
                let details: ((ReaderLocation) -> (chapter: String?, page: Int?))? =
                    usesPublicationNavigator ? { publicationBookmarkDetails($0) } : nil
                bookmarkPanel.content(afterSelection: didNavigate, interactive: session.ready, publicationDetails: details)
            }
        case .annotations: notes(didNavigate: didNavigate)
        case .ai: aiPanel
        case .search: searchPanel(didNavigate: didNavigate)
        case .pages: EmptyView()
        }
    }

    private var usesPublicationNavigator: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    private func publicationDeletion(_ section: ReaderSidebarSection) -> ReaderPublicationDeletion? {
        switch section {
        case .bookmarks:
            guard let bookmarkPanel, let remove = bookmarkPanel.removeMultiple else { return nil }
            return .init(ids: Set(bookmarkPanel.bookmarks.map(\.id)), remove: remove)
        case .annotations:
            guard session.hasLoadedMarks else { return nil }
            return .init(ids: Set(session.marks.map(\.id)), remove: session.removeTextMarks)
        default:
            return nil
        }
    }

    private var showingPublicationNavigator: Bool {
        usesPublicationNavigator && sidebarSection?.isPublicationNavigation == true
    }

    private var publicationNavigatorPosition: String? {
        guard showingPublicationNavigator, let position = session.ebookPosition else { return nil }
        if let page = position.renderedPage, let count = session.ebookFooter?.count {
            return String(localized: "Page \(page) of \(count)")
        }
        return position.previewDetail
    }

    private func publicationBookmarkDetails(_ location: ReaderLocation) -> (chapter: String?, page: Int?) {
        (session.chapterTitle(for: location), session.pageNumber(for: location))
    }

    private var spreadChapterTitle: String? {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, session.showsTwoPages {
            if book.format == .epub, let viewport = session.layout?.configuration.viewport,
               viewport.height >= viewport.width {
                return nil
            }
            return session.progress?.chapter ?? session.ebookPosition?.previewTitle ?? ""
        }
        #endif
        return nil
    }

    private var publicationReadingStatus: String? {
        guard book.format == .epub else { return nil }
        guard let viewport = session.layout?.configuration.viewport,
              viewport.height >= viewport.width || session.showsTwoPages,
              let remaining = session.ebookFooter?.pagesRemaining else { return nil }
        return remaining == 1 ? String(localized: "1 page left in chapter")
            : String(localized: "\(remaining) pages left in chapter")
    }

    private var readingContent: some View {
        let isPaginated = appearance.flow == .paginated || session.fixed
        let canScrub = isTabActive && session.ready && session.error == nil && session.selectedLocation == nil
            && !editingNote && !showingAppearance && isPaginated
        #if os(macOS)
        let progressInFooter = false
        let position = isPaginated ? session.ebookPosition : nil
        let paperColors = ebookPaperColors
        let footerInk = paperColors.ink
        let showFooterDetails = windowAppearsActive && (hoveringReadingViewport || interactingWithProgress)
        #else
        let position = canScrub ? session.ebookPosition : nil
        #if os(iOS)
        let progressInFooter = UIDevice.current.userInterfaceIdiom == .pad
        #else
        let progressInFooter = false
        #endif
        let footerInk = progressInFooter ? Color(cgColor: ReaderEPUBTypography.foreground(appearance.theme)) : nil
        let showFooterDetails = true
        #endif
        return ZStack {
            session.readingSurface(acceptsArrows: isTabActive && session.ready && !editingNote && !showingAppearance
                                       && !showingPublicationNavigator,
                                   pageMode: appearance.flow == .paginated)
                #if os(macOS)
                .environment(\.readerUsesSharedPaper, true)
                .environment(\.readerEditEPUBHighlightNote, ReaderAction(owner: commandOwner) {
                    edit($0, existing: true)
                })
                #else
                .environment(\.readerEbookProgressOverlayVisible, !progressInFooter && position != nil && showsProgressBar)
                #endif
            if let error = session.error {
                ContentUnavailableView("Could Not Read Book", systemImage: "book.closed",
                                       description: Text(error))
                    .background(.background)
            } else if !session.ready {
                ProgressView("Opening Book")
            }
        }
        .overlay {
            if isTabActive && session.ready && session.error == nil
                && !editingNote && !showingAppearance {
                ReaderPageEdgeControls(rightToLeft: session.progress?.rightToLeft ?? false,
                                       canGoToPrevious: session.canGoToPreviousPage, canGoToNext: session.canGoToNextPage,
                                       turnRight: session.turnFromEdge)
                    #if os(macOS)
                    .environment(\.readerPageArrowInk, paperColors.ink)
                    #endif
            }
        }
        #if !os(macOS)
        .overlay(alignment: .bottom) {
            if !progressInFooter, let position {
                progressBar(position, visible: showsProgressBar)
                    .padding(.horizontal, ReaderEbookProgressBar.horizontalPadding)
                    .padding(.bottom, ReaderEbookProgressBar.bottomPadding)
            }
        }
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isPaginated && session.error == nil {
                VStack(spacing: 0) {
                    #if os(iOS)
                    if progressInFooter { compactProgress(position, ink: footerInk) }
                    #endif
                    ReaderEbookPageFooter(position: session.ebookFooter,
                                          canGoBack: isTabActive && session.canGoBack,
                                          canGoForward: isTabActive && session.canGoForward,
                                          goBack: { session.navigate("back") },
                                          goForward: { session.navigate("forward") },
                                          paperInk: footerInk, showsDetails: showFooterDetails,
                                          showsRemaining: !progressInFooter,
                                          trailingControlsInset: footerOptionsInset)
                    #if os(macOS)
                    Group {
                        if let position {
                            progressBar(position, visible: hoveringProgressEdge && showFooterDetails,
                                        acceptsInput: canScrub && windowAppearsActive, showsThumb: showFooterDetails) {
                                interactingWithProgress = $0
                            }
                                .padding(.horizontal, 8)
                                .foregroundStyle(paperColors.ink)
                        } else {
                            Color.clear.frame(height: ReaderEbookProgressBar.stripHeight)
                        }
                    }
                    #endif
                }
                #if os(iOS)
                .background {
                    if progressInFooter {
                        Color(cgColor: ReaderEPUBTypography.background(appearance.theme))
                    }
                }
                .overlay(alignment: .trailing) {
                    if progressInFooter, isTabActive && showsProgressBar {
                        footerOptions.foregroundStyle(footerInk ?? Color.primary)
                            .padding(.trailing, 12)
                    }
                }
                #endif
            }
        }
        #if os(macOS)
        .background(paperColors.paper, ignoresSafeAreaEdges: .vertical)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { readingHeight = $0 }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point):
                hoveringReadingViewport = true
                hoveringProgressEdge = point.y >= readingHeight - 92
            case .ended:
                hoveringReadingViewport = false
                hoveringProgressEdge = false
            }
        }
        #endif
    }

    private var footerOptionsInset: CGFloat {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && isTabActive && showsProgressBar ? 44 : 0
        #else
        0
        #endif
    }

    #if os(iOS)
    private func compactProgress(_ position: ReaderEbookPosition?, ink: Color?) -> some View {
        Group {
            if let position {
                progressBar(position, visible: showsProgressBar, compactFooter: true)
                    .foregroundStyle(ink ?? Color.primary)
                    .frame(maxWidth: ReaderEbookProgressBar.footerWidth)
                    .padding(.horizontal, 48)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: ReaderEbookProgressBar.footerHeight)
        .zIndex(1)
    }

    private var footerOptions: some View {
        Menu {
            if let remaining = session.ebookFooter?.pagesRemaining {
                if remaining == 1 { Text("1 page left in chapter") }
                else { Text("\(remaining) pages left in chapter") }
                Divider()
            }
            Button("Contents", systemImage: "list.bullet") { sidebarSection = .contents }
            Button("Search in Book", systemImage: "magnifyingglass", action: toggleSearch)
                .disabled(!session.ready)
            Button("Appearance", systemImage: "textformat.size") { showingAppearance = true }
                .disabled(!session.ready)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 21))
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reading Options")
    }
    #endif

    #if os(macOS)
    private var ebookPaperColors: (paper: Color, ink: Color) {
        let theme = session.layout?.configuration.appearance.theme ?? appearance.theme
        return (Color(cgColor: ReaderEPUBTypography.background(theme)),
                Color(cgColor: ReaderEPUBTypography.foreground(theme)))
    }
    #endif

    private func progressBar(_ position: ReaderEbookPosition, visible: Bool, acceptsInput: Bool = true,
                             showsThumb: Bool = true, compactFooter: Bool = false,
                             onInteractionChange: @escaping (Bool) -> Void = { _ in }) -> ReaderEbookProgressBar {
        ReaderEbookProgressBar(position: position, preview: session.previewEbookPosition,
                               prepare: session.prepareEbookPreview, seek: session.seekEbookPosition,
                               step: { session.navigate($0 ? "next" : "previous") },
                               rightToLeft: session.progress?.rightToLeft == true,
                               visible: visible, acceptsInput: acceptsInput,
                               showsThumb: showsThumb, compactFooter: compactFooter,
                               onInteractionChange: onInteractionChange)
    }

    private var showsProgressBar: Bool { controls?.hidden != true }

    private func aiBookPassages(for question: String) async throws -> [ReaderAITextPassage] {
        guard isTabActive else { throw ReaderAIBookSearch.Failure.unavailable }
        return try await session.aiBookPassages(for: question)
    }

    @ViewBuilder
    private var readerToolbar: some View {
        Button("AI", systemImage: "sparkles") {
            sidebarSection = sidebarSection == .ai ? nil : .ai
        }
        .disabled(!session.ready)
        Button("Search in Book", systemImage: "magnifyingglass", action: toggleSearch)
            .disabled(!session.ready)
        Menu("Highlights and Notes", systemImage: "highlighter") {
            Button("Copy Selection", systemImage: "document.on.document") { copySelection() }
                .disabled(session.selectedLocation?.quote?.isEmpty != false)
            Button("Look Up Selection", systemImage: "character.book.closed") {
                if let lookupTerm { lookup = ReaderDictionaryTerm(text: lookupTerm) }
            }.disabled(lookupTerm == nil)
            Menu("Highlight Selection") {
                ForEach(ReaderTextMark.Color.allCases) { color in
                    Button(color.name) { session.addTextMark(color: color) }
                }
            }
            .disabled(session.selectedLocation == nil)
            Button("Add Note") {
                if let location = session.selectedLocation {
                    edit(ReaderTextMark(bookID: book.id, location: location, color: .yellow), existing: false)
                }
            }
            .disabled(session.selectedLocation == nil)
            if saveReaderNoteExcerpt != nil {
                Button("Add to Note", systemImage: "note.text") { saveExcerpt() }
                    .disabled(session.selectedLocation == nil)
            }
            Divider()
            Button("Show Highlights and Notes") { sidebarSection = .annotations }
            Button("Export Notes as Markdown") { preparingNotes = true }.disabled(session.marks.isEmpty || preparingNotes)
        }
        .disabled(!session.ready)
        #if os(iOS)
        .keyboardShortcut("f")
        #endif
        ReaderReflowSpeechMenu(session: session)
        Button("Appearance", systemImage: "textformat.size") { showingAppearance.toggle() }
            .disabled(!session.ready)
            .popover(isPresented: $showingAppearance) { appearanceMenu }
        Menu("Jump History", systemImage: "arrow.turn.up.left") {
            Button("Go Back", systemImage: "arrow.left") { session.navigate("back") }
                .disabled(!session.canGoBack)
            Button("Go Forward", systemImage: "arrow.right") { session.navigate("forward") }
                .disabled(!session.canGoForward)
        }
        .disabled(!session.canGoBack && !session.canGoForward)
    }

    private var appearanceMenu: some View {
        let settings = Binding(get: { appearance }, set: { settings in
            guard session.ready, appearance != settings else { return }
            appearance = settings
            session.applyAppearance(settings)
        })
        return ReaderWebAppearanceView(appearance: settings, fixed: session.fixed,
                                       showsFixedSpreads: session.supportsFixedSpreads,
                                       readingPanels: session.isReadingPanels,
                                       resetMagnification: session.resetMagnification)
    }

    private func toggleSearch() {
        if sidebarSection == .search { sidebarSection = nil }
        else { showSearch() }
    }

    private var bookContentWithNavigation: some View {
        readerAndSidebar
        .environment(\.readerBookToolbar, bookmarkToolbar)
        .environment(\.addEbookSelectionToNote, excerptSelectionAction)
        .task {
            let settings = await session.appearanceStore.load(for: book.generation)
            guard !Task.isCancelled else { return }
            appearance = settings
            let restored = initialPosition == nil || initialPosition == book.location ? onPositionRestored : nil
            await session.open(file: file, book: book, edition: edition, initialPosition: initialPosition,
                               appearance: appearance, location: onLocation, restored: restored) { url in openURL(url) }
        }
        .task(id: session.ready ? resumeRequest?.id : nil) {
            guard session.ready, let resumeRequest else { return }
            let location = await session.resumeReading(at: resumeRequest.location)
            guard !Task.isCancelled else { return }
            onResume?(resumeRequest.id, location, location?.reachedPublicationEnd == true)
        }
        .task(id: ReaderAINoteCitationLoad(request: noteCitationRequest?.id, ready: isTabActive && session.ready)) {
            guard isTabActive, session.ready, let request = noteCitationRequest,
                  handledNoteCitation != request.id, request.reference.source.bookScope == book.generation else { return }
            guard request.matches(book.generation, revision: edition?.id) else {
                handledNoteCitation = request.id
                request.finish(false)
                return
            }
            let opened = await session.openAICitation(request.reference.target)
            guard !Task.isCancelled else { return }
            handledNoteCitation = request.id
            request.finish(opened)
        }
        #if os(macOS)
        .onChange(of: controls?.hidden) { _, _ in showingAppearance = false }
        #endif
        .onChange(of: jump) { _, value in
            if let target = value?.location { Task { await session.goToAnchor(target, recordsReading: true) } }
        }
    }

    private var bookmarkToolbar: ReaderBookToolbar? {
        guard var toolbar = bookToolbar else { return nil }
        let visible = (bookmarkPanel?.bookmarks ?? []).filter { session.showsBookmark($0.location) }
        if let first = visible.first {
            let page = session.ebookPosition?.renderedPage
            let bookmarksByPage = Dictionary(grouping: visible) { session.pageNumber(for: $0.location) }
            if let page, let bookmarks = bookmarksByPage[page] {
                toolbar.bookmarkIDs = Set(bookmarks.map(\.id))
            } else if let firstPage = session.pageNumber(for: first.location), let bookmarks = bookmarksByPage[firstPage] {
                toolbar.bookmarkIDs = Set(bookmarks.map(\.id))
            } else {
                toolbar.bookmarkIDs = [first.id]
            }
        }
        if let onAddBookmark {
            let addAtReadingPosition = toolbar.addBookmark
            toolbar.addBookmark = {
                if let location = session.visiblePanBookmarkLocation() { onAddBookmark(location) }
                else { addAtReadingPosition() }
            }
        }
        return toolbar
    }

    var body: some View {
        bookContentWithNavigation
        .alert("Could Not Save Excerpt", isPresented: Binding(get: { excerptError != nil },
                                                               set: { if !$0 { excerptError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(excerptError ?? "")
        }
        .onChange(of: isTabActive, initial: true) { _, active in
            session.acceptsPageArrows = active && !showingPublicationNavigator
            if active, let controls {
                session.toggleReadingControls = { [weak controls] in controls?.toggle() }
            } else {
                session.toggleReadingControls = nil
            }
        }
        .onChange(of: showingPublicationNavigator) { _, visible in session.acceptsPageArrows = isTabActive && !visible }
        .onChange(of: isTabActive) { _, active in
            if !active {
                preparingNotes = false
                showingAppearance = false
                session.deactivate()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task { await session.reloadMarks() }
        }
        .sheet(item: $lookup) { item in ReaderDictionaryView(term: item.text) }
        .task(id: preparingNotes) {
            guard preparingNotes else { return }
            do {
                let document = try await session.exportNotes(title: book.title)
                guard !Task.isCancelled, session.ready, preparingNotes else { return }
                notesExport = document
                exportingNotes = true
            } catch {
                guard !Task.isCancelled, preparingNotes else { return }
                exportError = error.localizedDescription
            }
            preparingNotes = false
        }
        .fileExporter(isPresented: $exportingNotes, document: notesExport, contentType: ReaderMarkdownNotes.contentType,
                      defaultFilename: String(localized: "\(book.title) Notes.md")) { result in
            notesExport = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("Book Note", isPresented: $editingNote) {
            TextField("Note", text: $noteText)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                guard var mark = noteTarget else { return }
                let note = String(noteText.prefix(4_000))
                if editingExistingNote {
                    if noteText != mark.note { session.updateTextMark(mark.id, note: note, color: nil) }
                } else {
                    mark.note = note
                    session.saveTextMark(mark)
                }
            }
        }
        .alert("Notes", isPresented: Binding(get: { session.markError != nil },
                                             set: { if !$0 { session.clearMarkError() } })) {
            Button("OK", role: .cancel) { session.clearMarkError() }
        } message: {
            Text(session.markError ?? "")
        }
        .alert("Reading Preferences", isPresented: Binding(get: { session.appearanceStore.error != nil },
            set: { if !$0 { session.appearanceStore.error = nil } })) {
            Button("OK", role: .cancel) { session.appearanceStore.error = nil }
        } message: { Text(session.appearanceStore.error ?? "") }
        .alert("Reading Position", isPresented: Binding(get: { session.positionError != nil },
            set: { if !$0 { session.clearPositionError() } })) {
            Button("OK", role: .cancel) { session.clearPositionError() }
        } message: { Text(session.positionError ?? "") }
        .alert("Search in Book", isPresented: Binding(get: { session.searchNavigationError != nil },
            set: { if !$0 { session.clearSearchNavigationError() } })) {
            Button("OK") { session.clearSearchNavigationError() }
        } message: { Text(session.searchNavigationError ?? "") }
        .modifier(ReaderReflowSpeechAlerts(session: session, active: isTabActive))
        .alert("Could Not Export Notes", isPresented: Binding(get: { exportError != nil },
                                                              set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: { Text(exportError ?? "") }
        .onDisappear {
            preparingNotes = false
            session.stop()
        }
    }

    private var lookupTerm: String? {
        guard let text = session.selectedLocation?.quote?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.utf16.count <= 128, !text.contains(where: \.isNewline) else { return nil }
        return text
    }

    private func copySelection() {
        guard let selector = session.selectedLocation?.selector else { return }
        Task {
            guard let text = await session.selectionText(selector), !text.isEmpty else { return }
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #else
            UIPasteboard.general.string = text
            #endif
        }
    }

    private func contents(didNavigate: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !usesPublicationNavigator, let progress = session.progress {
                VStack(alignment: .leading, spacing: 4) {
                    if let chapter = progress.chapter {
                        Text(chapter).font(.headline).accessibilityAddTraits(.isHeader)
                    }
                    if let index = progress.sectionIndex, let count = progress.sectionCount, count > 0 {
                        Text("Section \(index + 1) of \(count)")
                    }
                    if let page = progress.page { Text("Print page \(page)") }
                    if let fraction = progress.fraction {
                        ProgressView(value: min(1, max(0, fraction)))
                            .accessibilityLabel("Reading progress")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding([.horizontal, .top], 10)
            }
            if !session.pages.isEmpty {
                Picker("Navigation", selection: $showingOriginalPages) {
                    Text("Contents").tag(false)
                    Text("Print Pages").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 10)
                .padding(.top, usesPublicationNavigator ? 10 : 0)
            }
            let printPages = showingOriginalPages && !session.pages.isEmpty
            let currentID = printPages ? session.progress?.pageID : session.progress?.chapterID
            List(printPages ? session.pages : session.outline) { entry in
                Group {
                    if let href = entry.href {
                        let selected = currentID != nil && entry.progressID == currentID
                        Button {
                            session.navigate("location", href)
                            didNavigate()
                        } label: {
                            if usesPublicationNavigator {
                                ReaderPublicationRow(page: printPages ? nil : session.pageNumber(for: entry)) {
                                    Text(entry.label).fontWeight(entry.depth == 0 ? .semibold : .regular)
                                }
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                            } else {
                                HStack {
                                    Text(entry.label)
                                    Spacer()
                                    if selected {
                                        Image(systemName: "checkmark").accessibilityHidden(true)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    } else {
                        Text(entry.label).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                    }
                }
                .padding(.leading, CGFloat(entry.depth) * 12)
                .accessibilityValue(printPages ? Text("") : Text("Level \(entry.depth + 1)"))
            }
        }
    }

    private func showSearch() {
        sidebarSection = .search
        searchFocused = true
    }

    private func searchPanel(didNavigate: @escaping () -> Void) -> some View {
        VStack {
            HStack {
                TextField("Search in book", text: $query)
                    .focused($searchFocused)
                    .onSubmit { session.search(query) }
                    .task { searchFocused = true }
                Button("Search") { session.search(query) }
                if session.searching || session.textIndex.isWorking {
                    Button("Cancel") { session.cancelSearch() }
                }
            }
            ReaderSearchStatus(session: session.textIndex)
            List {
                ForEach(session.textIndex.matches) { match in
                    Button {
                        session.openSearchHit(match)
                        didNavigate()
                    } label: { Text(match.excerpt).lineLimit(3) }
                }
                ForEach(session.matches) { match in
                    Button {
                        session.navigate("location", match.cfi)
                        didNavigate()
                    } label: { Text(match.text).lineLimit(3) }
                }
            }
        }
        .padding()
    }

    private func notes(didNavigate: @escaping () -> Void) -> some View {
        Group {
            if !session.hasLoadedMarks {
                ReaderBookHighlightsPreview(marks: previewMarks)
            } else if session.marks.isEmpty {
                ContentUnavailableView("No Highlights or Notes", systemImage: "highlighter")
            } else {
                List(session.marks.sorted { $0.createdAt > $1.createdAt }) { mark in
                    ReaderPublicationSelectableRow(id: mark.id, action: {
                        Task { if await session.goToAnchor(mark.location, recordsReading: true) != nil { didNavigate() } }
                    }) {
                        if usesPublicationNavigator {
                            ReaderPublicationRow(page: session.pageNumber(for: mark.location), date: mark.createdAt) {
                                ReaderBookMarkLabel(mark: mark, showsColor: true)
                            }
                        } else {
                            ReaderBookMarkLabel(mark: mark)
                        }
                    } menu: {
                        if saveReaderNoteExcerpt != nil {
                            Button("Add to Note", systemImage: "note.text") { saveExcerpt(mark: mark) }
                        }
                        Button("Edit Note") {
                            didNavigate()
                            edit(mark, existing: true)
                        }
                        Menu("Highlight Color") {
                            ForEach(ReaderTextMark.Color.allCases) { color in
                                Button(color.name) {
                                    session.updateTextMark(mark.id, note: nil, color: color)
                                }
                            }
                        }
                        Button("Relocate Highlight to Selection") { session.relocateTextMark(mark) }
                            .disabled(session.selectedLocation?.selector == nil)
                        Button("Remove Highlight", role: .destructive) { session.removeTextMark(mark) }
                    }
                    .accessibilityValue(mark.note.isEmpty ? Text("Highlight") : Text("Note"))
                }
            }
        }.frame(minWidth: 270, minHeight: 200)
    }

    private var excerptSelectionAction: ReaderAction<Void>? {
        guard isTabActive, saveReaderNoteExcerpt != nil else { return nil }
        return ReaderAction(owner: commandOwner) { _ in saveExcerpt() }
    }

    private func saveExcerpt(mark: ReaderTextMark? = nil) {
        guard isTabActive, let saveReaderNoteExcerpt else { return }
        Task {
            do {
                let passage: ReaderAITextPassage?
                if let mark { passage = try await session.excerptPassage(for: mark) }
                else { passage = await session.aiSelectionPassage() }
                guard !Task.isCancelled, let passage, let target = passage.citation else { throw ReaderNoteError.invalidExcerpt }
                let draft = ReaderNoteExcerptDraft(book: book, revision: edition?.id, target: target, quote: passage.text,
                                                   annotationID: mark?.id)
                guard draft.isValid else { throw ReaderNoteError.invalidExcerpt }
                saveReaderNoteExcerpt(draft)
            } catch {
                if !Task.isCancelled { excerptError = error.localizedDescription }
            }
        }
    }

    private func edit(_ mark: ReaderTextMark, existing: Bool) {
        noteTarget = mark
        noteText = mark.note
        editingExistingNote = existing
        editingNote = true
    }

}

private struct ReaderDictionaryTerm: Identifiable {
    let text: String
    var id: String { text }
}

#if os(macOS)
private struct ReaderDictionaryView: View {
    let term: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let definition = DCSCopyTextDefinition(nil, term as CFString, CFRange(location: 0, length: term.utf16.count))?
            .takeRetainedValue() as String?
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(term).font(.title2.bold()).textSelection(.enabled)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(definition ?? String(localized: "No definition found in your dictionaries."))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }.padding().frame(width: 440, height: 260)
    }
}
#else
private struct ReaderDictionaryView: UIViewControllerRepresentable {
    let term: String

    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    func updateUIViewController(_ viewController: UIReferenceLibraryViewController, context: Context) {}
}
#endif
