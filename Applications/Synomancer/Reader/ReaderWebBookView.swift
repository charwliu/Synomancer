import Observation
import SwiftUI
import WebKit
#if os(macOS)
import CoreServices
#endif

struct ReaderReflowBookView<Session: ReaderReflowSession>: View {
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
    @State private var session: Session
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

    init(file: URL, book: ReaderBook, jump: ReaderBookmark?, session: Session, edition: ReaderDerivedEPUB? = nil,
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
        if session is ReaderEPUBSession {
            panel.readBookPassages = { question in try await aiBookPassages(for: question) }
            panel.readSummarySource = {
                guard isTabActive, let source = session.aiSummarySource() else { throw ReaderAIBookSummary.Failure.noReadableText }
                return source
            }
        }
        return panel
    }

    private var readerAndSidebar: some View {
        let sections: [ReaderSidebarSection] = bookmarkPanel == nil ? [.contents, .annotations, .ai]
            : [.contents, .bookmarks, .annotations, .ai]
        let printPages: Binding<Bool>? = session.pages.isEmpty ? nil : $showingOriginalPages
        let layout = ReaderSidebarLayout(section: $sidebarSection, sections: sections,
                                         publicationTitle: book.title, publicationTheme: appearance.theme,
                                         publicationPosition: publicationNavigatorPosition, publicationPrintPages: printPages,
                                         publicationDeletion: publicationDeletion,
                                         spreadChapterTitle: spreadChapterTitle) {
            readingContent
        } panel: { section, didNavigate in
            sidebarContent(section, didNavigate: didNavigate)
        } tools: {
            readerToolbar
        }
        return layout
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
        let native = session as? ReaderEPUBSession
        return (native?.chapterTitle(for: location), native?.pageNumber(for: location))
    }

    private var spreadChapterTitle: String? {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad, session.showsTwoPages {
            return session.progress?.chapter ?? session.ebookPosition?.previewTitle ?? ""
        }
        #endif
        return nil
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
        .overlay(alignment: .bottom) {
            if isTabActive, session is ReaderWebSession, session.selectedLocation != nil, saveReaderNoteExcerpt != nil {
                Button("Add to Note", systemImage: "note.text") { saveExcerpt() }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 12)
            }
        }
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
        if session is ReaderWebSession {
            if session.fixed { return (Color(nsColor: .textBackgroundColor), Color(nsColor: .textColor)) }
            switch appearance.theme {
            case .light: return (.white, Color(white: 0.086))
            case .paper:
                return (Color(red: 247 / 255, green: 243 / 255, blue: 235 / 255),
                        Color(red: 38 / 255, green: 34 / 255, blue: 30 / 255))
            case .dark:
                return (Color(red: 25 / 255, green: 26 / 255, blue: 30 / 255), Color(white: 0.933))
            }
        }
        let theme = (session as? ReaderEPUBSession)?.layout?.configuration.appearance.theme ?? appearance.theme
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
        guard var toolbar = bookToolbar, let native = session as? ReaderEPUBSession else { return bookToolbar }
        toolbar.isBookmarked = bookmarkPanel?.bookmarks.contains { native.showsBookmark($0.location) } == true
        if let onAddBookmark {
            let addAtReadingPosition = toolbar.addBookmark
            toolbar.addBookmark = {
                if let location = native.visiblePanBookmarkLocation() { onAddBookmark(location) }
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
            if !usesPublicationNavigator && !session.pages.isEmpty {
                Picker("Navigation", selection: $showingOriginalPages) {
                    Text("Contents").tag(false)
                    Text("Print Pages").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 10)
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
                                ReaderPublicationRow(page: printPages ? nil : (session as? ReaderEPUBSession)?.pageNumber(for: entry)) {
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
                            ReaderPublicationRow(page: (session as? ReaderEPUBSession)?.pageNumber(for: mark.location), date: mark.createdAt) {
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
        guard isTabActive, saveReaderNoteExcerpt != nil, session is ReaderEPUBSession else { return nil }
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

@MainActor
@Observable
final class ReaderWebSession: NSObject, ReaderReflowSession, WKNavigationDelegate, WKScriptMessageHandler {
    let speechID = UUID()
    var toggleReadingControls: (() -> Void)?

    typealias OutlineItem = ReaderReflowOutlineItem
    typealias SearchItem = ReaderReflowSearchItem
    typealias Progress = ReaderReflowProgress

    private struct Entry: Decodable {
        let id: Int?
        let label: String?
        let href: String?
        let subitems: [Entry]?
    }

    private struct Match: Decodable {
        struct Excerpt: Decodable {
            let pre: String?
            let match: String?
            let post: String?
        }

        let cfi: String
        let excerpt: Excerpt
    }

    private struct SearchResult: Decodable {
        let subitems: [Match]?
        let cfi: String?
        let excerpt: Match.Excerpt?
    }

    private struct CitationText: Decodable {
        let text: String
        let index: Int
    }

    private struct Message: Decodable {
        let event: String
        let toc: [Entry]?
        let pages: [Entry]?
        let location: ReaderLocation?
        let progress: Progress?
        let reading: Bool?
        let restored: Bool?
        let canGoBack: Bool?
        let canGoForward: Bool?
        let previousPositionPage: Int?
        let nextPositionPage: Int?
        let fixed: Bool?
        let horizontalOverflow: Bool?
        let message: String?
        let url: URL?
        let title: String?
        let author: String?
        let language: String?
        let cover: String?
        let direction: String?
        let sweep: String?
        let searchUnits: Int?
        let progressStarts: [Double?]?
        let progressTitles: [String?]?
        let progressPrintPages: [String?]?
        let progressChapterIDs: [Int?]?
        let fixedPositionGroups: [[Int]]?
    }

    private(set) var browser: WKWebView?
    private(set) var outline: [OutlineItem] = []
    private(set) var pages: [OutlineItem] = []
    private(set) var progress: Progress?
    private var progressStarts: [Double?] = []
    private var progressTitles: [String?] = []
    private var progressPrintPages: [String?] = []
    private var progressChapterIDs: [Int?] = []
    private var previousPositionPage: Int?
    private var nextPositionPage: Int?
    private var fixedPositionGroups: [[Int]] = []
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var matches: [SearchItem] = []
    private var isSearchingWeb = false
    private var searchNavigation: UUID?
    var searching: Bool { isSearchingWeb || searchNavigation != nil }
    let textIndex = ReaderSearchSession()
    private(set) var searchNavigationError: String?
    private(set) var ready = false
    private(set) var fixed = false
    private(set) var horizontalOverflow = false
    var acceptsPageArrows = true
    private(set) var error: String?
    private(set) var markError: String?
    private(set) var positionError: String?
    let appearanceStore: ReaderWebAppearanceStore
    private(set) var speechError: String?
    private(set) var selectedLocation: ReaderLocation?
    private(set) var marks: [ReaderTextMark] = []
    private(set) var hasLoadedMarks = false
    private var markReloadID = UUID()
    private var book: ReaderBook?
    private var initialPosition: ReaderLocation?
    private var appearance = ReaderWebAppearance()
    private var narrationSelector: String?
    #if os(iOS)
    private var pageTurnTask: Task<Void, Never>?
    private var pageTurnGeneration = UUID()
    private weak var pageCurl: ReaderWebPageCurl?
    #endif
    private var updateLocation: ((ReaderLocation, Bool, Bool) -> Void)?
    private var didRestorePosition: (() -> Void)?
    private var openExternal: ((URL) -> Void)?
    private let library: ReaderLibrary
    private let readingLease: ReaderReadingLease?
    private let readOnly: Bool

    init(library: ReaderLibrary = .shared, readingLease: ReaderReadingLease? = nil, readOnly: Bool = false) {
        self.library = library
        self.appearanceStore = ReaderWebAppearanceStore(library: library)
        self.readingLease = readingLease
        self.readOnly = readOnly
    }

    private var edition: ReaderDerivedEPUB?

    var canGoToPreviousPage: Bool { true }
    var canGoToNextPage: Bool { true }

    @ViewBuilder
    func readingSurface(acceptsArrows: Bool, pageMode: Bool) -> some View {
        if let browser {
            Group {
                #if os(macOS)
                ReaderWebPlatformView(view: browser)
                    .modifier(ReaderPageArrowKeys(enabled: acceptsArrows,
                                                  spaceTurnsRight: fixed || pageMode ? progress?.rightToLeft != true : nil,
                                                  turn: turnWithArrow))
                    .background {
                        ReaderTrackpadPageInput(enabled: acceptsArrows && (fixed ? !horizontalOverflow : pageMode),
                                                canTurn: { self.selectedLocation == nil }, turn: turnWithTrackpad)
                    }
                #else
                let spaceTurnsPage = UIDevice.current.userInterfaceIdiom == .pad && (fixed || pageMode)
                ReaderWebPlatformView(view: browser, turn: acceptsArrows ? { right in self.turnWithArrow(right) } : nil,
                                      spaceTurnsRight: spaceTurnsPage ? progress?.rightToLeft != true : nil)
                #endif
            }
        }
    }

    func deactivate() {
        cancelIndexedSearchNavigation()
        guard let browser else { return }
        #if os(macOS)
        if let responder = browser.window?.firstResponder as? NSView, responder.isDescendant(of: browser) {
            _ = browser.window?.makeFirstResponder(nil)
        }
        #else
        cancelPageTurn()
        browser.endEditing(true)
        #endif
    }

    func exportNotes(title: String) async throws -> ReaderMarkdownNotes {
        guard let browser else { throw CancellationError() }
        let document = try await ReaderMarkdownNotes(title: title, marks: marks, browser: browser,
                                                      revision: edition?.file.fingerprint ?? book?.id ?? "")
        guard self.browser === browser else { throw CancellationError() }
        return document
    }

    func open(file: URL, book: ReaderBook, edition: ReaderDerivedEPUB? = nil, initialPosition: ReaderLocation? = nil,
              appearance: ReaderWebAppearance = .init(),
              location: @escaping (ReaderLocation, Bool, Bool) -> Void,
              restored: (() -> Void)? = nil,
              external: @escaping (URL) -> Void) {
        guard browser == nil else { return }
        guard let configuration = ReaderWebResources.configuration(file: file, size: edition?.file.bytes ?? book.bytes, readingLease: readingLease) else {
            error = String(localized: "The bundled book renderer is unavailable.")
            return
        }
        self.book = book
        self.initialPosition = initialPosition
        self.edition = edition
        self.appearance = appearance
        error = nil
        updateLocation = location
        didRestorePosition = restored
        openExternal = external
        configuration.userContentController.add(self, name: "reader")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        browser = view
        view.load(URLRequest(url: ReaderWebResources.page))
    }

    func stop() {
        stopReading()
        textIndex.stop()
        isSearchingWeb = false
        searchNavigation = nil
        #if os(iOS)
        cancelPageTurn()
        #endif
        toggleReadingControls = nil
        browser?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        browser?.stopLoading()
        browser = nil
        ready = false
        horizontalOverflow = false
        outline = []
        pages = []
        progress = nil
        canGoBack = false
        canGoForward = false
        marks = []
        hasLoadedMarks = false
        selectedLocation = nil
        narrationSelector = nil
        progressStarts = []
        progressTitles = []
        progressPrintPages = []
        progressChapterIDs = []
        previousPositionPage = nil
        nextPositionPage = nil
        fixedPositionGroups = []
        updateLocation = nil
        didRestorePosition = nil
        openExternal = nil
        initialPosition = nil
    }

    var showsTwoPages: Bool {
        guard ready else { return false }
        if fixed, let ebookPosition, case .pages(let pages, _) = ebookPosition.label {
            return pages.lowerBound != pages.upperBound
        }
        return progress?.spread == true
    }

    var ebookFooter: ReaderEbookFooterPosition? {
        guard let position = ebookPosition else { return nil }
        var footer = ReaderEbookFooterPosition(placeholder: position.description,
                                              previousPage: previousPositionPage, nextPage: nextPositionPage)
        if case .pages(let range, let count) = position.label {
            let pages = Array(range)
            let ordered = progress?.rightToLeft == true ? Array(pages.reversed()) : pages
            footer.pages = ordered.enumerated().map { ordinal, page in
                let center = (CGFloat(ordinal) + 0.5) / CGFloat(ordered.count)
                return .init(number: page + 1, center: center)
            }
            footer.count = count
            let end = range.upperBound
            if progressChapterIDs.indices.contains(end), let chapter = progressChapterIDs[end] {
                let next = progressChapterIDs.indices.dropFirst(end + 1).first { progressChapterIDs[$0] != chapter }
                footer.pagesRemaining = (next ?? count) - end - 1
            }
        }
        return footer
    }

    var ebookPosition: ReaderEbookPosition? {
        guard ready, let progress, let section = progress.sectionIndex, let count = progress.sectionCount, count > 0 else {
            return nil
        }
        if fixed { return fixedEbookPosition(at: section, count: count) }
        guard let fraction = progress.fraction, fraction.isFinite, !progressStarts.isEmpty else { return nil }
        return .init(fraction: fraction, label: .section(title: progress.chapter, index: section, count: count),
                     authoredPage: progress.page)
    }

    func previewEbookPosition(_ fraction: Double) -> ReaderEbookPosition? {
        guard ready, let count = progress?.sectionCount, count > 0 else { return nil }
        if fixed, let index = ReaderEbookPosition.fixedPage(at: fraction, count: count) {
            return fixedEbookPosition(at: index, count: count)
        }
        guard let index = ReaderEbookPosition.webSection(at: fraction, starts: progressStarts), index < count else { return nil }
        let title = progressTitles.indices.contains(index) ? progressTitles[index] : nil
        let page = progressPrintPages.indices.contains(index) ? progressPrintPages[index] : nil
        return .init(fraction: min(1, max(0, fraction)), label: .section(title: title, index: index, count: count),
                     authoredPage: page)
    }

    private func fixedEbookPosition(at section: Int, count: Int) -> ReaderEbookPosition {
        let pages: ClosedRange<Int>
        if progress?.singleFixedPage != true, fixedPositionGroups.indices.contains(section),
           let start = fixedPositionGroups[section].first, let end = fixedPositionGroups[section].last {
            pages = start...end
        } else {
            pages = section...section
        }
        var position = ReaderEbookPosition.fixedPosition(pages, count: count)
        let title = progressTitles.indices.contains(section) ? progressTitles[section] : nil
        position.chapterTitle = title ?? String(localized: "Section \(section + 1) of \(count)")
        return position
    }

    func seekEbookPosition(_ fraction: Double) {
        guard fraction.isFinite, let position = previewEbookPosition(fraction) else { return }
        #if os(iOS)
        cancelPageTurn()
        #endif
        switch position.label {
        case .pages(let group, _):
            guard let section = progress?.sectionIndex, !group.contains(section) else { return }
            invoke("await window.reader.navigate('page-index', value)", ["value": group.lowerBound])
        case .section:
            invoke("await window.reader.navigate('fraction', value)", ["value": min(1, max(0, fraction))])
        }
    }

    func navigate(_ direction: String, _ value: String = "") {
        #if os(iOS)
        if direction != "previous" && direction != "next" { cancelPageTurn() }
        #endif
        invoke("await window.reader.navigate(direction, value)", ["direction": direction, "value": value])
    }

    @discardableResult
    func goToAnchor(_ location: ReaderLocation, recordsReading: Bool = true) async -> ReaderLocation? {
        await openSavedLocation(location, recordsReading: recordsReading, allowsApproximation: false)
    }

    func resumeReading(at location: ReaderLocation) async -> ReaderLocation? {
        await openSavedLocation(location, recordsReading: false, allowsApproximation: true)
    }

    private func openSavedLocation(_ location: ReaderLocation, recordsReading: Bool,
                                   allowsApproximation: Bool) async -> ReaderLocation? {
        guard ready, let browser else { return nil }
        #if os(iOS)
        cancelPageTurn()
        #endif
        do {
            let anchor = try JSONSerialization.jsonObject(with: JSONEncoder().encode(location))
            let result = try await browser.callAsyncJavaScript(
                "return await window.reader.goToAnchor(anchor, reading, allowsApproximation)",
                arguments: ["anchor": anchor, "reading": recordsReading, "allowsApproximation": allowsApproximation],
                in: nil, contentWorld: .page)
            guard !Task.isCancelled, self.browser === browser else { return nil }
            if result is Bool { return nil }
            if let response = result as? [String: Any], response["approximate"] as? Bool == true {
                positionError = String(localized: "Opened near the saved reading position. Its original anchor was kept.")
                return nil
            }
            if let result, JSONSerialization.isValidJSONObject(result) {
                let data = try JSONSerialization.data(withJSONObject: result)
                return try JSONDecoder().decode(ReaderLocation.self, from: data)
            }
            positionError = String(localized: "This saved position could not be located. Its original anchor was kept.")
        } catch {
            if !Task.isCancelled, self.browser === browser { positionError = error.localizedDescription }
        }
        return nil
    }

    func clearPositionError() { positionError = nil }

    func turnWithArrow(_ right: Bool) {
        guard selectedLocation == nil else { return }
        turnFromEdge(right)
    }

    func turnFromEdge(_ right: Bool) {
        guard ready, acceptsPageArrows else { return }
        invoke("await window.reader.turnWithArrow(right)", ["right": right])
    }

    #if os(macOS)
    func turnWithTrackpad(_ right: Bool) {
        guard ready, acceptsPageArrows else { return }
        invoke("await window.reader.turnWithTrackpad(right)", ["right": right])
    }
    #endif

    #if os(iOS)
    func cancelPageTurn() {
        pageTurnGeneration = UUID()
        pageTurnTask?.cancel()
        pageTurnTask = nil
        pageCurl?.finish()
    }

    private func queuePageTurn(direction: String, sweep: ReaderWebPageCurl.Sweep) {
        guard let browser, ready, direction == "next" || direction == "previous" else { return }
        let previous = pageTurnTask
        let generation = pageTurnGeneration
        pageCurl?.finish()
        pageTurnTask = Task { [weak self, weak browser] in
            await previous?.value
            guard let self, let browser, self.browser === browser,
                  generation == pageTurnGeneration, !Task.isCancelled else { return }
            await turnPage(browser, direction: direction, sweep: sweep, generation: generation)
        }
    }

    private func turnPage(_ browser: WKWebView, direction: String, sweep: ReaderWebPageCurl.Sweep, generation: UUID) async {
        pageCurl?.finish()
        let size = browser.bounds.size
        let reducedMotion = UIAccessibility.isReduceMotionEnabled
        let old = reducedMotion ? nil : await ReaderWebPageCurl.snapshot(of: browser, afterUpdate: false)
        guard generation == pageTurnGeneration, !Task.isCancelled else { return }
        let cover = size == browser.bounds.size ? old.flatMap { ReaderWebPageCurl(image: $0, covering: browser) } : nil
        pageCurl = cover
        var animating = false
        defer { if !animating { cover?.finish() } }
        do {
            let result = try await browser.callAsyncJavaScript(
                "return await window.reader.commitPageTurn(direction, animated)",
                arguments: ["direction": direction, "animated": cover != nil], in: nil, contentWorld: .page)
            guard result as? Bool == true, let cover, generation == pageTurnGeneration,
                  let target = await ReaderWebPageCurl.snapshot(of: browser, afterUpdate: true),
                  generation == pageTurnGeneration else { return }
            let paper: UIColor = switch appearance.theme {
            case .light: .white
            case .paper: UIColor(red: 0.97, green: 0.95, blue: 0.92, alpha: 1)
            case .dark: UIColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 1)
            }
            cover.reveal(target, sweep: sweep, paper: paper)
            animating = true
        } catch {
            if generation == pageTurnGeneration { self.error = error.localizedDescription }
        }
    }
    #endif

    func applyAppearance(_ settings: ReaderWebAppearance) {
        guard let book, appearance != settings else { return }
        #if os(iOS)
        cancelPageTurn()
        #endif
        do {
            let options = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings))
            appearance = settings
            invoke("await window.reader.style(options)", ["options": options])
        } catch {
            appearanceStore.error = error.localizedDescription
            return
        }
        if !readOnly { appearanceStore.save(settings, for: book.generation) }
    }

    func resetMagnification() {
        guard ready, fixed else { return }
        invoke("window.reader.resetMagnification()", [:])
    }

    func readAloud(selection: String? = nil) {
        guard ready, let browser, let revision = edition?.file.fingerprint ?? book?.id,
              selection == nil || selectedLocation?.selector == selection else { return }
        let selector = selection ?? selectedLocation?.selector ?? narrationSelector
        let selectionOnly = selection != nil
        speechError = nil
        let source = ReaderWebSpeech { [weak self, weak browser] index in
            guard let self, let browser, self.browser === browser else { throw CancellationError() }
            let value = try await browser.callAsyncJavaScript("return await window.reader.speechChapter(anchor, selectionOnly, index, revision)",
                arguments: ["anchor": selector as Any? ?? NSNull(), "selectionOnly": selectionOnly,
                            "index": index as Any? ?? NSNull(), "revision": revision], in: nil, contentWorld: .page)
            try Task.checkCancellation()
            guard self.browser === browser else { throw CancellationError() }
            guard let value, !(value is NSNull) else { return nil }
            guard JSONSerialization.isValidJSONObject(value) else { throw ReaderFailure.invalidFormat }
            return try JSONDecoder().decode(ReaderWebSpeech.Chapter.self, from: JSONSerialization.data(withJSONObject: value))
        }
        do {
            try SpeechSynthesizer.shared.read(source.stream(), for: speechID, onEmpty: { [weak self] in
                self?.speechError = String(localized: "There is no readable text at this position.")
            }, onInterrupted: { [weak self] in
                self?.speechError = String(localized: "Reading was interrupted. Choose a position and start reading again.")
            })
        } catch { speechError = error.localizedDescription }
    }

    func stopReading() {
        SpeechSynthesizer.shared.stopReading(for: speechID)
    }

    func clearSpeechError() { speechError = nil }

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        matches.removeAll()
        searchNavigation = nil
        invoke("window.reader.clearIndexedSearch()", [:])
        if textIndex.unitCount > 0 && textIndex.error == nil {
            isSearchingWeb = false
            invoke("void window.reader.search('')", [:])
            textIndex.search(trimmed)
        } else {
            textIndex.clearMatches()
            isSearchingWeb = !trimmed.isEmpty
            invoke("void window.reader.search(query)", ["query": trimmed])
        }
    }

    func cancelSearch() {
        textIndex.cancel()
        cancelIndexedSearchNavigation()
        if isSearchingWeb {
            isSearchingWeb = false
            invoke("void window.reader.search('')", [:])
        }
    }

    private func cancelIndexedSearchNavigation() {
        guard let request = searchNavigation else { return }
        searchNavigation = nil
        invoke("window.reader.cancelIndexedSearchHit(request)", ["request": request.uuidString])
    }

    func openSearchHit(_ hit: ReaderSearchHit) {
        guard let browser else { return }
        #if os(iOS)
        cancelPageTurn()
        #endif
        let request = UUID()
        searchNavigation = request
        Task { [weak self, weak browser] in
            guard let self, let browser, self.browser === browser, searchNavigation == request else { return }
            let result = try? await browser.callAsyncJavaScript(
                "return await window.reader.goToIndexedSearchHit(unit, passage, offset, length, match, request)",
                arguments: ["unit": hit.unit, "passage": hit.passage, "offset": hit.range.location,
                            "length": hit.range.length, "match": hit.match, "request": request.uuidString], in: nil, contentWorld: .page)
            guard self.browser === browser, searchNavigation == request else { return }
            searchNavigation = nil
            if result as? String != "superseded", result as? Bool != true {
                searchNavigationError = String(localized: "Could not locate the search result. Rebuild the search index and try again.")
            }
        }
    }

    func clearSearchNavigationError() { searchNavigationError = nil }

    private func indexSearchText(in book: ReaderBook, units: Int) {
        guard units > 0, let browser else { return }
        let corpus = ReaderSearchDocument(bookID: book.id, fingerprint: edition?.file.fingerprint ?? book.id, format: edition == nil ? book.format : .epub,
                                          generation: book.generation.number)
        textIndex.open(.init(document: corpus, unitCount: units, library: library) { [weak browser] unit in
            guard let browser else { throw CancellationError() }
            var chapter: [String] = []
            var done = false
            while !done {
                try Task.checkCancellation()
                let value = try await browser.callAsyncJavaScript(
                    "return await window.reader.searchChapterBatch(unit, start)",
                    arguments: ["unit": unit, "start": chapter.count], in: nil, contentWorld: .page)
                guard let payload = value as? [String: Any], let passages = payload["passages"] as? [String],
                      let complete = payload["done"] as? Bool, complete || !passages.isEmpty else {
                    throw ReaderFailure.invalidFormat
                }
                chapter.append(contentsOf: passages)
                done = complete
            }
            return chapter
        })
    }

    func clearMarkError() { markError = nil }

    func addTextMark(color: ReaderTextMark.Color) {
        guard let book, let selectedLocation else { return }
        saveTextMark(ReaderTextMark(bookID: book.id, location: selectedLocation, color: color))
    }

    func saveTextMark(_ mark: ReaderTextMark) {
        guard let book, book.id == mark.bookID else { return }
        var scoped = mark
        scoped.libraryGeneration = book.libraryGeneration
        updateTextMarks { try await self.library.saveTextMark(scoped) }
    }

    func updateTextMark(_ id: String, note: String?, color: ReaderTextMark.Color?) {
        guard let scope = book?.generation else { return }
        updateTextMarks { try await self.library.updateTextMark(id, in: scope, note: note, color: color) }
    }

    func removeTextMark(_ mark: ReaderTextMark) {
        updateTextMarks { try await self.library.deleteTextMark(mark.id) }
    }

    func removeTextMarks(_ ids: Set<String>) async throws {
        guard !readOnly, ready else { throw ReaderFailure.missingBook }
        let activeBrowser = browser
        try await library.deleteTextMarks(ids.intersection(marks.map(\.id)))
        if browser === activeBrowser { await reloadMarks() }
        ReaderCloudController.shared.requestSync()
    }

    func relocateTextMark(_ mark: ReaderTextMark) {
        guard let book, let selectedLocation, book.id == mark.bookID else { return }
        updateTextMarks {
            try await self.library.relocateTextMark(mark.id, in: book.generation, to: selectedLocation)
        }
    }

    func reloadMarks() async {
        guard !readOnly, ready, let book, let browser else { return }
        let ticket = UUID()
        markReloadID = ticket
        do {
            let updated = try await library.textMarks(for: book.generation).sorted { $0.id < $1.id }
            guard self.browser === browser, ready, ticket == markReloadID, !Task.isCancelled else { return }
            hasLoadedMarks = true
            guard updated != marks else { return }
            marks = updated
            let data = try JSONEncoder().encode(updated)
            let json = try JSONSerialization.jsonObject(with: data)
            invoke("await window.reader.setMarks(marks)", ["marks": json])
        } catch {
            if self.browser === browser, ticket == markReloadID { markError = error.localizedDescription }
        }
    }

    private func updateTextMarks(_ action: @escaping @MainActor () async throws -> Void) {
        guard !readOnly else { return }
        Task {
            do {
                try await action()
                await reloadMarks()
                ReaderCloudController.shared.requestSync()
            } catch { markError = error.localizedDescription }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.scheme == "synoreader",
              message.frameInfo.request.url?.host == "reader",
              let body = message.body as? String, body.utf8.count < 2 * 1024 * 1024,
              let data = body.data(using: .utf8)
        else { return }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           json["event"] as? String == "search" {
            receiveSearch(json["result"])
            return
        }
        guard let event = try? JSONDecoder().decode(Message.self, from: data) else { return }
        switch event.event {
        case "ready":
            if let book {
                var position: [String: Any] = [:]
                if let location = initialPosition ?? book.location, let data = try? JSONEncoder().encode(location),
                   let encoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    position = encoded
                }
                var parameters: [String: Any] = ["format": (edition == nil ? book.format : .epub).rawValue, "size": edition?.file.bytes ?? book.bytes,
                                                 "position": position, "revision": edition?.file.fingerprint ?? book.id,
                                                 "needsCover": !readOnly && edition == nil && book.coverPreview == nil]
                #if os(iOS)
                parameters["pageCurl"] = UIDevice.current.userInterfaceIdiom == .pad
                parameters["spaceTurnsPage"] = UIDevice.current.userInterfaceIdiom == .pad
                #elseif os(macOS)
                parameters["spaceTurnsPage"] = true
                #endif
                if let data = try? JSONEncoder().encode(appearance),
                   let options = try? JSONSerialization.jsonObject(with: data) {
                    parameters["appearance"] = options
                }
                invoke("await window.reader.openBook(parameters)", ["parameters": parameters])
            }
        case "opened":
            outline = flatten(event.toc ?? [])
            pages = flatten(event.pages ?? [])
            progress = event.progress
            progressStarts = event.progressStarts ?? []
            progressTitles = event.progressTitles ?? []
            progressPrintPages = event.progressPrintPages ?? []
            progressChapterIDs = event.progressChapterIDs ?? []
            fixedPositionGroups = event.fixedPositionGroups ?? []
            fixed = event.fixed ?? false
            ready = true
            narrationSelector = event.location?.selector
            if !readOnly, let book, let units = event.searchUnits { indexSearchText(in: book, units: units) }
            if let location = event.location { updateLocation?(location, false, false) }
            if event.restored == true { didRestorePosition?() }
            if !readOnly { Task { await reloadMarks() } }
        case "selection":
            selectedLocation = event.location
        case "horizontal-overflow":
            horizontalOverflow = event.horizontalOverflow == true
        case "location":
            progress = event.progress
            if let location = event.location {
                narrationSelector = location.selector
                let reading = event.reading == true
                let finished = reading && location.reachedPublicationEnd == true
                updateLocation?(location, finished, reading)
            }
        case "history":
            canGoBack = event.canGoBack ?? false
            canGoForward = event.canGoForward ?? false
            previousPositionPage = event.previousPositionPage
            nextPositionPage = event.nextPositionPage
        case "reading-tap":
            toggleReadingControls?()
        case "page-arrow":
            if let direction = event.direction, direction == "right" || direction == "left" {
                turnWithArrow(direction == "right")
            }
        #if os(iOS)
        case "page-turn":
            if let direction = event.direction, let sweep = event.sweep.flatMap(ReaderWebPageCurl.Sweep.init(rawValue:)) {
                queuePageTurn(direction: direction, sweep: sweep)
            }
        #endif
        case "external":
            if let url = event.url, ReaderExternalLink.isWebURL(url) {
                openExternal?(url)
            }
        case "preview":
            guard !readOnly, edition == nil else { return }
            if let book {
                let metadata = ReaderPublicationMetadata(title: event.title, author: event.author,
                                                         language: event.language, encodedCover: event.cover)
                Task {
                    do {
                        try await library.updatePublicationPreview(
                            book.id, metadata: metadata,
                            expectedGeneration: book.generation.number)
                        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        ReaderCloudController.shared.requestSync()
                    } catch { self.error = error.localizedDescription }
                }
            }
        case "error":
            error = event.message ?? String(localized: "The book could not be displayed.")
        default: break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.targetFrame?.isMainFrame == true {
            return url.scheme == "synoreader" && url.host == "reader" && url.path == "/index.html" ? .allow : .cancel
        }
        return url.scheme == "blob" || url.absoluteString == "about:blank" ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        self.error = error.localizedDescription
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        stopReading()
        textIndex.cancel()
        isSearchingWeb = false
        searchNavigation = nil
        error = String(localized: "The book renderer closed unexpectedly. Reopen the book to continue.")
    }

    func selectionText(_ selector: String) async -> String? {
        guard let browser else { return nil }
        let value = try? await browser.callAsyncJavaScript("return await window.reader.selectionText(selector)",
            arguments: ["selector": selector], in: nil, contentWorld: .page)
        guard self.browser === browser else { return nil }
        return value as? String
    }

    func aiSelectionPassage() async -> ReaderAITextPassage? {
        guard let location = selectedLocation, let browser,
              let passage = try? await captureCitation(location, in: browser),
              selectedLocation == location else { return nil }
        return passage
    }

    func excerptPassage(for mark: ReaderTextMark) async throws -> ReaderAITextPassage? {
        guard let book, let browser, mark.bookID == book.id, (mark.libraryGeneration ?? 0) == book.generation.number else { return nil }
        return try await captureCitation(mark.location, in: browser)
    }

    private func captureCitation(_ location: ReaderLocation, in browser: WKWebView) async throws -> ReaderAITextPassage? {
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(location))
        guard let cited = try await citationText(location, arguments: ["anchor": json], in: browser) else { return nil }
        let label = String(localized: "Section \(cited.index + 1)")
        let target = ReaderAICitationTarget(label: label, anchor: .web(location), text: cited.text)
        return target.isValid ? .init(text: cited.text, citation: target) : nil
    }

    private func citationText(_ location: ReaderLocation, arguments: [String: Any], in browser: WKWebView) async throws -> CitationText? {
        guard ready, location.publicationRevision == (edition?.file.fingerprint ?? book?.id) else { return nil }
        let value = try await browser.callAsyncJavaScript("return await window.reader.citationText(anchor)",
                                                           arguments: arguments, in: nil, contentWorld: .page)
        guard !Task.isCancelled, self.browser === browser, let value, JSONSerialization.isValidJSONObject(value) else { return nil }
        let data = try JSONSerialization.data(withJSONObject: value)
        let cited = try JSONDecoder().decode(CitationText.self, from: data)
        return (0..<1_000_000).contains(cited.index) && cited.text.utf8.count <= 32_768 ? cited : nil
    }

    func openAICitation(_ target: ReaderAICitationTarget) async -> Bool {
        guard ready, target.isValid, case .web(let location) = target.anchor, let browser else { return false }
        #if os(iOS)
        cancelPageTurn()
        #endif
        do {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(location))
            guard let cited = try await citationText(location, arguments: ["anchor": json], in: browser),
                  target.matches(cited.text) else { return false }
            let opened = try await browser.callAsyncJavaScript("return await window.reader.goToCitation(anchor, text)",
                arguments: ["anchor": json, "text": cited.text], in: nil, contentWorld: .page)
            return !Task.isCancelled && self.browser === browser && (opened as? Bool == true)
        } catch {
            return false
        }
    }

    private func invoke(_ script: String, _ arguments: [String: Any]) {
        guard let browser else { return }
        Task { [weak self] in
            do {
                _ = try await browser.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
            } catch {
                if self?.browser === browser { self?.error = error.localizedDescription }
            }
        }
    }

    private func flatten(_ entries: [Entry]) -> [OutlineItem] {
        var result: [OutlineItem] = []
        func append(_ entries: [Entry], depth: Int) {
            guard depth < 40 else { return }
            for entry in entries {
                let label = entry.label?.trimmingCharacters(in: .whitespacesAndNewlines)
                let href = entry.href.flatMap { $0.isEmpty ? nil : $0 }
                if label?.isEmpty == false || href != nil {
                    result.append(OutlineItem(id: result.count, label: label.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Section"),
                                              href: href, progressID: entry.id, depth: depth))
                    append(entry.subitems ?? [], depth: depth + 1)
                } else {
                    append(entry.subitems ?? [], depth: depth)
                }
            }
        }
        append(entries, depth: 0)
        return result
    }

    private func receiveSearch(_ value: Any?) {
        if value as? String == "done" {
            isSearchingWeb = false
            return
        }
        guard isSearchingWeb, let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let result = try? JSONDecoder().decode(SearchResult.self, from: data)
        else { return }
        let items: [Match]
        if let nested = result.subitems {
            items = nested
        } else if let cfi = result.cfi, let excerpt = result.excerpt {
            items = [Match(cfi: cfi, excerpt: excerpt)]
        } else {
            return
        }
        var existing = Set(matches.map(\.id))
        for item in items where matches.count < 500 && existing.insert(item.cfi).inserted {
            matches.append(SearchItem(
                cfi: item.cfi, text: [item.excerpt.pre, item.excerpt.match, item.excerpt.post].compactMap { $0 }.joined()))
        }
    }
}

#if os(macOS)
private struct ReaderWebPlatformView: NSViewRepresentable {
    let view: WKWebView

    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#else
private struct ReaderWebPlatformView: UIViewRepresentable {
    let view: WKWebView
    let turn: ((Bool) -> Void)?
    let spaceTurnsRight: Bool?

    func makeUIView(context: Context) -> ReaderPageKeySurface {
        if UIDevice.current.userInterfaceIdiom == .pad {
            view.scrollView.contentInsetAdjustmentBehavior = .never
        }
        return ReaderPageKeySurface(view)
    }

    func updateUIView(_ surface: ReaderPageKeySurface, context: Context) {
        surface.configure(turn, spaceTurnsRight: spaceTurnsRight)
    }
    static func dismantleUIView(_ surface: ReaderPageKeySurface, coordinator: Void) { surface.configure(nil) }
}
#endif
