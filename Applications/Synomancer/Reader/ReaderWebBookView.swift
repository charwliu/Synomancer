import EBookSystemRenderer
import EBookLayout
import SwiftUI
#if os(macOS)
import CoreServices
#elseif os(iOS)
import UIKit
#endif

private struct PublicationSearchButtonStyle: ButtonStyle {
    #if os(macOS)
    private let diameter: CGFloat = 24
    #else
    private let diameter: CGFloat = 32
    #endif

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: diameter * 0.5, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: diameter, height: diameter)
            .background(.primary.opacity(configuration.isPressed ? 0.16 : 0.08), in: Circle())
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }
}

struct ReaderReflowBookView: View {
    let edition: ReaderDerivedEPUB?
    let file: URL
    let book: ReaderBook
    let jump: ReaderBookmark?
    let initialPosition: ReaderLocation?
    let onLocation: (ReaderLocation, Bool, Bool) -> Void
    let bookmarkPanel: ReaderBookmarkPanel?
    let onAddBookmark: ((ReaderLocation?, String?, Bool) -> Void)?
    let resumeRequest: ReaderPositionRequest?
    let onPositionRestored: (() -> Void)?
    let onResume: ((UUID, ReaderLocation?, Bool) -> Void)?
    let previewMarks: [ReaderTextMark]
    @State private var session: EBookSession
    @Binding var sidebarSection: ReaderSidebarSection?
    @State private var query = ""
    @State private var submittedSearchQuery = ""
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
    @Environment(\.readerUsesNativeEbookTitlebar) private var usesNativeEbookTitlebar
    #endif
    init(file: URL, book: ReaderBook, jump: ReaderBookmark?, session: EBookSession, edition: ReaderDerivedEPUB? = nil,
         sidebarSection: Binding<ReaderSidebarSection?>, previewMarks: [ReaderTextMark],
         initialPosition: ReaderLocation? = nil,
         onLocation: @escaping (ReaderLocation, Bool, Bool) -> Void, bookmarkPanel: ReaderBookmarkPanel? = nil,
         onAddBookmark: ((ReaderLocation?, String?, Bool) -> Void)? = nil,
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
        actions.reading = session.readingActions
        #if os(macOS)
        if session.canGoToPreviousPage {
            actions.desktop[.previous] = { session.navigate("previous") }
            actions.desktop[.up] = actions.desktop[.previous]
        }
        if session.canGoToNextPage {
            actions.desktop[.next] = { session.navigate("next") }
            actions.desktop[.down] = actions.desktop[.next]
        }
        if let navigation = session.chapterNavigation {
            actions.desktop[.chapterStart] = { session.jumpChapter(.beginning) }
            actions.desktop[.chapterEnd] = { session.jumpChapter(.end) }
            if navigation.hasPrevious { actions.desktop[.previousChapter] = { session.jumpChapter(.previous) } }
            if navigation.hasNext { actions.desktop[.nextChapter] = { session.jumpChapter(.next) } }
        }
        actions.desktop[.first] = { session.seekEbookPosition(0) }
        actions.desktop[.last] = { session.seekEbookPosition(1) }
        let panels: [(ReaderMenuActions.Item, ReaderSidebarSection)] = [
            (.bookmarks, .bookmarks), (.outline, .contents), (.summary, .annotations)
        ]
        for (item, panel) in panels {
            actions.desktop.toggle(item, sidebarSection == panel) {
                controls?.show()
                sidebarSection = sidebarSection == panel ? nil : panel
            }
        }
        if sidebarSection != nil { actions.desktop[.hidePanel] = { sidebarSection = nil } }
        let themes: [(ReaderMenuActions.Item, ReaderWebAppearance.Theme)] = [
            (.light, .light), (.paper, .paper), (.dark, .dark)
        ]
        for (item, theme) in themes {
            actions.desktop.toggle(item, appearance.theme == theme) {
                appearance.theme = theme
                session.applyAppearance(appearance)
            }
        }
        actions.desktop[.appearance] = { controls?.show(); showingAppearance.toggle() }
        if canOpenAI { actions.desktop[.ai] = { sidebarSection = sidebarSection == .ai ? nil : .ai } }
        if let bookToolbar, bookToolbar.canBookmark && !bookToolbar.isBookmarked {
            actions.desktop[.bookmark] = { bookToolbar.addBookmark() }
        }
        #endif
        actions.find = showSearch
        if session.canGoBack { actions.back = { session.navigate("back") } }
        if session.canGoForward { actions.forward = { session.navigate("forward") } }
        if !session.pages.isEmpty {
            actions.goToPage = {
                controls?.show()
                showingOriginalPages = true
                sidebarSection = .contents
            }
        }
        if session.selectedLocation != nil { actions.highlight = { session.addTextMark(color: .yellow) } }
        if !session.marks.isEmpty && !preparingNotes { actions.export = { preparingNotes = true } }
        return actions
    }

    private var aiPanel: some View {
        #if os(macOS)
        ApplicationEntry(chatDetailOnly: true, readBookContext: readChatContext)
            .environment(\.readerChatActions, ReaderChatActions(
                readBookPassages: aiBookPassages,
                readSummarySource: aiSummarySource,
                fingerprint: { isTabActive ? edition?.file.fingerprint ?? book.id : nil },
                openCitation: { target in
                    guard isTabActive else { return false }
                    return await session.openAICitation(target)
                }
            ))
        #else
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
        panel.readSummarySource = aiSummarySource
        return panel
        #endif
    }

    private func aiSummarySource() async throws -> ReaderAIBookSummary.Source {
        guard isTabActive, let source = session.aiSummarySource() else { throw ReaderAIBookSummary.Failure.noReadableText }
        return source
    }

    #if os(macOS)
    private func readChatContext(_ scope: ReaderChatContext.Scope) throws -> ReaderChatContext {
        guard isTabActive else { throw ReaderChatContextError.noReadableText }
        let source = ReaderAISource(title: book.title, author: book.author, format: book.format.rawValue.uppercased())
        return try ReaderChatContext(source: source, scope: scope, currentText: session.aiCurrentText(),
                                     selection: session.aiSelectedText())
    }
    #endif

    private var canOpenAI: Bool {
        #if os(macOS)
        true
        #else
        !session.opensExternalFile
        #endif
    }

    private var hasIPadEPUBToolbar: Bool {
        #if os(iOS)
        usesFullReader && book.format == .epub && UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    private var effectivePaperTheme: ReaderWebAppearance.Theme {
        session.layout?.configuration.appearance.theme ?? appearance.theme
    }

    private var readerAndSidebar: some View {
        let sections: [ReaderSidebarSection] = (bookmarkPanel == nil ? [.contents, .annotations]
            : [.contents, .bookmarks, .annotations]) + (canOpenAI ? [.ai] : [])
        // AI chat can stay open with selected source text while the reading controls fade.
        let allowsIdleHide = (hasIPadEPUBToolbar && sidebarSection == .ai)
            || (sidebarSection == nil && session.selectedLocation == nil)
        let layout = ReaderSidebarLayout(section: $sidebarSection, sections: sections,
                                         publicationTitle: book.title, publicationTheme: effectivePaperTheme,
                                         isEPUB: book.format == .epub,
                                         publicationPosition: publicationNavigatorPosition,
                                         publicationDeletion: publicationDeletion,
                                         publicationSearch: usesFullReader,
                                         showsPublicationNavigationButtons: !usesFullReader || hasIPadEPUBToolbar,
                                         showsPublicationBackButton: usesFullReader,
                                         showsPublicationTabStrip: !hasIPadEPUBToolbar,
                                         showsPublicationBookmarkButton: !editsDesktopBookmarks,
                                         showsPublicationHeaderBookmarkButton: !hasIPadEPUBToolbar,
                                         usesPublicationPopovers: editsDesktopBookmarks,
                                         spreadChapterTitle: spreadChapterTitle,
                                         currentChapterTitle: session.currentChapterTitle,
                                         publicationReadingStatus: publicationReadingStatus,
                                         usesFullReader: usesFullReader,
                                         publicationPopoverActions: publicationPopoverActions,
                                         publicationAI: canOpenAI ? AnyView(publicationAIButton) : nil) {
            readingContent
        } panel: { section, didNavigate in
            sidebarContent(section, didNavigate: didNavigate)
        } tools: {
            readerToolbar
        }
        return layout
        .modifier(ReaderIdleImmersion(enabled: enablesIdleImmersion && isTabActive && session.ready
            && session.error == nil && allowsIdleHide && !showingAppearance && !editingNote
            && lookup == nil && !exportingNotes
            && exportError == nil && excerptError == nil))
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
                    usesFullReader ? { publicationBookmarkDetails($0) } : nil
                bookmarkPanel.content(afterSelection: editsDesktopBookmarks ? {} : didNavigate,
                                      interactive: session.ready, editsOnClick: editsDesktopBookmarks,
                                      publicationDetails: details)
            }
        case .annotations: notes(didNavigate: didNavigate)
        case .ai: aiPanel
        case .search:
            if usesFullReader {
                publicationSearchPanel(session, close: didNavigate)
            } else {
                searchPanel(didNavigate: didNavigate)
            }
        case .pages: EmptyView()
        }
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

    private func publicationPopoverActions(_ section: ReaderSidebarSection) -> AnyView? {
        guard section == .annotations, !session.marks.isEmpty else { return nil }
        return AnyView(Button("Export Notes as Markdown", systemImage: "square.and.arrow.up") {
            sidebarSection = nil
            preparingNotes = true
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .disabled(preparingNotes)
        .help("Export Notes as Markdown"))
    }

    private var showingPublicationNavigator: Bool {
        usesFullReader && sidebarSection?.isPublicationNavigation == true
    }

    private var editsDesktopBookmarks: Bool {
        #if os(macOS)
        book.format == .epub
        #else
        false
        #endif
    }

    private var enablesIdleImmersion: Bool {
        #if os(macOS)
        editsDesktopBookmarks
        #else
        usesFullReader
        #endif
    }

    private var showingPublicationPanel: Bool {
        showingPublicationNavigator || (usesFullReader && sidebarSection == .search)
    }

    private var publicationNavigatorPosition: String? {
        guard showingPublicationNavigator, let position = session.ebookPosition else { return nil }
        if let page = position.renderedPage, let count = session.ebookFooter?.count {
            return String(appLocalized: "Page \(page) of \(count)")
        }
        return position.previewDetail
    }

    private func publicationBookmarkDetails(_ location: ReaderLocation) -> (chapter: String?, page: Int?) {
        (session.chapterTitle(for: location), session.pageNumber(for: location))
    }

    private var spreadChapterTitle: String? {
        if usesFullReader, session.showsTwoPages {
            if book.format == .epub, let viewport = session.layout?.configuration.viewport,
               viewport.height >= viewport.width {
                return nil
            }
            return session.progress?.chapter ?? session.ebookPosition?.previewTitle ?? ""
        }
        return nil
    }

    private var publicationReadingStatus: String? {
        guard usesFullReader, book.format == .epub else { return nil }
        guard let viewport = session.layout?.configuration.viewport,
              viewport.height >= viewport.width || session.showsTwoPages,
              let remaining = session.ebookFooter?.pagesRemaining else { return nil }
        return remaining == 1 ? String(appLocalized: "1 page left in chapter")
            : String(appLocalized: "\(remaining) pages left in chapter")
    }

    private var readingContent: some View {
        let isPaginated = appearance.flow == .paginated || session.fixed
        let footer = session.ebookFooter
        let immersive = controls?.hidden == true
        let showsBottomProgress = isPaginated || immersive
        let canScrub = isTabActive && session.ready && session.error == nil && session.selectedLocation == nil
            && !editingNote && !showingAppearance && showsBottomProgress
        let progressInFooter = usesFullReader
        let showsFooterOptions = !editsDesktopBookmarks && !hasIPadEPUBToolbar
        let footerOptionsWidth: CGFloat = hasIPadEPUBToolbar ? 0 : 48
        let position = canScrub ? session.ebookPosition : nil
        let theme = effectivePaperTheme
        let paper = Color(cgColor: EBookTypography.background(theme).systemColor)
        let footerInk = progressInFooter ? Color(cgColor: EBookTypography.foreground(theme).systemColor) : nil
        return ZStack {
            session.readingSurface(acceptsArrows: isTabActive && session.ready && !editingNote && !showingAppearance
                                       && !showingPublicationPanel)
                #if os(macOS)
                .environment(\.readerUsesSharedPaper, true)
                .environment(\.readerEPUBBookmarkNavigatorIsOpen, isTabActive && editsDesktopBookmarks && sidebarSection == .bookmarks)
                #endif
                #if os(iOS)
                .environment(\.readerEPUBShowsAI, book.format == .epub && canOpenAI && sidebarSection == .ai
                             && UIDevice.current.userInterfaceIdiom == .pad)
                #endif
                .environment(\.readerEPUBPageBookmarks, pageBookmarks)
                .environment(\.readerEbookProgressOverlayVisible, !immersive && !progressInFooter && position != nil)
                .environment(\.readerEditEPUBHighlightNote, ReaderAction(owner: commandOwner) {
                    let mark = $0
                    edit(mark, existing: session.marks.contains { $0.id == mark.id })
                })
                .environment(\.readerSearchEPUBHighlight, ReaderAction(owner: commandOwner) { text in
                    query = text
                    showSearch()
                    if !usesFullReader { session.search(text) }
                })
                .allowsHitTesting(!session.showingVirtualCover)
                .accessibilityHidden(session.showingVirtualCover)
            if let error = session.error {
                ContentUnavailableView("Could Not Read Book", systemImage: "book.closed",
                                       description: Text(error))
                    .background(.background)
            } else if !session.ready {
                if book.format == .epub {
                    Color.clear.preference(key: ReaderOpeningCoverPreference.self, value: true)
                } else {
                    ProgressView("Opening Book")
                }
            } else if session.showingVirtualCover, let cover = session.virtualCover {
                paper.overlay {
                    Image(decorative: cover, scale: 1)
                        .resizable().scaledToFit()
                }
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("Book Cover"))
                .accessibilityAddTraits(.isButton)
                .onTapGesture { session.navigate("next", "") }
                .gesture(DragGesture(minimumDistance: 20).onEnded { drag in
                    let delta = drag.translation
                    if abs(delta.width) > abs(delta.height) {
                        session.turnFromEdge(delta.width < 0)
                    } else if delta.height < 0 {
                        session.navigate("next", "")
                    }
                })
            }
        }
        .overlayPreferenceValue(ReaderPageBookmarkHitRegions.self) { bookmarkHitRegions in
            if isTabActive && session.ready && session.error == nil
                && !editingNote && !showingAppearance {
                ReaderPageEdgeControls(rightToLeft: session.progress?.rightToLeft ?? false,
                                       canGoToPrevious: session.canGoToPreviousPage, canGoToNext: session.canGoToNextPage,
                                       bookmarkHitRegions: bookmarkHitRegions,
                                       turnRight: session.turnFromEdge)
                    #if os(macOS)
                    .environment(\.readerPageArrowInk, footerInk ?? Color.primary)
                    #endif
            }
        }
        .overlay(alignment: .bottom) {
            if !immersive, !progressInFooter, let position {
                progressBar(position, visible: true)
                    .padding(.horizontal, ReaderEbookProgressBar.horizontalPadding)
                    .padding(.bottom, ReaderEbookProgressBar.bottomPadding)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if isPaginated && session.error == nil && !session.showingVirtualCover {
                VStack(spacing: 0) {
                    ReaderEbookPageFooter(position: footer,
                                          canGoBack: isTabActive && !progressInFooter && session.canGoBack,
                                          canGoForward: isTabActive && !progressInFooter && session.canGoForward,
                                          goBack: { session.navigate("back") },
                                          goForward: { session.navigate("forward") },
                                          paperInk: footerInk, showsRemaining: !progressInFooter)
                    if progressInFooter {
                        Color.clear
                            .frame(height: ReaderEbookProgressBar.bottomStatusHeight)
                            .overlay {
                                if let position {
                                    progressBar(position, visible: true, floating: true, hidesWhenIdle: immersive,
                                                trailingControlWidth: footerOptionsWidth, inBottomStatusArea: true)
                                        .foregroundStyle(footerInk ?? Color.primary)
                                        .padding(.horizontal, 8)
                                }
                            }
                            .overlay(alignment: .leading) {
                                if isTabActive && session.ready {
                                    footerHistory.padding(.leading, 12)
                                }
                            }
                            .overlay(alignment: .trailing) {
                                if isTabActive && session.ready && showsFooterOptions {
                                    footerOptions
                                        .padding(.trailing, 12)
                                }
                            }
                    }
                }
                .background(progressInFooter ? paper : .clear, ignoresSafeAreaEdges: .bottom)
            }
        }
        .overlay(alignment: .bottom) {
            if immersive, !(progressInFooter && isPaginated), canScrub, let position {
                progressBar(position, visible: true, floating: true, hidesWhenIdle: true,
                            trailingControlWidth: progressInFooter ? footerOptionsWidth : 0, inBottomStatusArea: progressInFooter)
                    .foregroundStyle(footerInk ?? Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.bottom, ReaderEbookProgressBar.bottomPadding)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !isPaginated, usesFullReader, isTabActive, session.ready, session.error == nil {
                footerHistory.padding(.leading, 12)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !isPaginated, usesFullReader, isTabActive, session.error == nil, showsFooterOptions {
                footerOptions
                    .padding(.trailing, 12)
            }
        }
        #if os(macOS)
        .background(paper, ignoresSafeAreaEdges: .bottom)
        #else
        .background(paper, ignoresSafeAreaEdges: .vertical)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        #endif
    }

    private var footerHistory: some View {
        ReaderEbookFooterHistoryButton(canGoBack: session.canGoBack, canGoForward: session.canGoForward,
                                      previousPage: session.previousEbookPage, nextPage: session.nextEbookPage,
                                      goBack: { session.navigate("back") }, goForward: { session.navigate("forward") })
    }

    private var footerOptions: some View {
        Menu {
            if let remaining = session.ebookFooter?.pagesRemaining {
                if remaining == 1 { Text("1 page left in chapter") }
                else { Text("\(remaining) pages left in chapter") }
                Divider()
            }
            if !editsDesktopBookmarks {
                Button("Contents", systemImage: "list.bullet") { sidebarSection = .contents }
            }
            Button("Search in Book", systemImage: "magnifyingglass", action: toggleSearch)
                .disabled(!session.ready)
            Button("Appearance", systemImage: "textformat.size") { showingAppearance = true }
                .disabled(!session.ready)
            #if os(macOS)
            selectionToolsMenu()
            #else
            if session.selectedLocation != nil { selectionToolsMenu() }
            #endif
            if !session.marks.isEmpty {
                Button("Export Notes as Markdown", systemImage: "square.and.arrow.up") { preparingNotes = true }
                    .disabled(preparingNotes)
            }
        } label: {
            ReaderRoundButtonLabel(symbol: "ellipsis")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reading Options")
        .popover(isPresented: usesFullReader ? $showingAppearance : .constant(false)) {
            appearanceMenu
        }
    }

    private func progressBar(_ position: ReaderEbookPosition, visible: Bool, acceptsInput: Bool = true,
                             showsThumb: Bool = true, compactFooter: Bool = false, floating: Bool = false,
                             hidesWhenIdle: Bool = false, trailingControlWidth: CGFloat = 0,
                             inBottomStatusArea: Bool = false,
                             onInteractionChange: @escaping (Bool) -> Void = { _ in }) -> ReaderEbookProgressBar {
        let pageJump = floating ? session.ebookPageCount.map {
            ReaderEbookProgressBar.PageJump(count: $0, go: session.jumpToEbookPage)
        } : nil
        return ReaderEbookProgressBar(position: position, preview: session.previewEbookPosition,
                               prepare: session.prepareEbookPreview, seek: session.seekEbookPosition,
                               step: { session.navigate($0 ? "next" : "previous") },
                               rightToLeft: session.progress?.rightToLeft == true,
                               visible: visible, acceptsInput: acceptsInput,
                               showsThumb: showsThumb, compactFooter: compactFooter, floating: floating,
                               hidesWhenIdle: hidesWhenIdle, trailingControlWidth: trailingControlWidth,
                               inBottomStatusArea: inBottomStatusArea, pageJump: pageJump,
                               onInteractionChange: onInteractionChange)
    }

    private func aiBookPassages(for question: String) async throws -> [ReaderAITextPassage] {
        guard isTabActive else { throw ReaderAIBookSearch.Failure.unavailable }
        return try await session.aiBookPassages(for: question)
    }

    @ViewBuilder
    private var readerToolbar: some View {
        if editsDesktopBookmarks || hasIPadEPUBToolbar { publicationReadingOptions }
        if !usesFullReader {
            Button("Search in Book", systemImage: "magnifyingglass", action: toggleSearch)
                .disabled(!session.ready)
            selectionToolsMenu()
        }
        if hasIPadEPUBToolbar || editsDesktopBookmarks {
            #if os(iOS) || os(macOS)
            ReaderSpeechToolbar(actions: session.readingActions, ready: session.ready,
                                identifierPrefix: "ReaderEPUB", ink: hasIPadEPUBToolbar ? epubToolbarInk : nil)
            #endif
        } else {
            ReaderReflowSpeechMenu(session: session, round: usesFullReader && !usesFlatTitlebarTools,
                                   showsRoundBackground: showsToolbarButtonBackground)
        }
        if !usesFullReader {
            Button("Appearance", systemImage: "textformat.size") { showingAppearance.toggle() }
                .disabled(!session.ready)
                .popover(isPresented: $showingAppearance) { appearanceMenu }
            Menu("Jump History", systemImage: "arrow.turn.up.left") { historyActions }
                .disabled(!session.canGoBack && !session.canGoForward)
        }
    }

    private var publicationAIButton: some View {
        Button {
            sidebarSection = sidebarSection == .ai ? nil : .ai
        } label: {
            if usesFullReader && !usesFlatTitlebarTools {
                ReaderRoundButtonLabel(symbol: "sparkles", ink: hasIPadEPUBToolbar ? epubToolbarInk : nil,
                                       showsBackground: showsToolbarButtonBackground)
                    .accessibilityLabel("AI")
            } else {
                Label("AI", systemImage: "sparkles")
            }
        }
        .disabled(!session.ready)
    }

    // The page theme can differ from the system appearance on iPad.
    private var epubToolbarInk: Color { appearance.theme == .dark ? .white : .black }

    private var showsToolbarButtonBackground: Bool {
        #if os(iOS)
        !usesFullReader
        #else
        true
        #endif
    }

    private var usesFlatTitlebarTools: Bool {
        #if os(macOS)
        usesNativeEbookTitlebar
        #else
        false
        #endif
    }

    private var publicationReadingOptions: some View {
        #if os(iOS)
        let appearanceArrowEdge = Edge.top
        #else
        let appearanceArrowEdge = Edge.bottom
        #endif
        return HStack(spacing: 3) {
            Button {
                sidebarSection = nil
                showingAppearance.toggle()
            } label: {
                Image(systemName: "textformat.size")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 32, height: 32)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Appearance")
            .accessibilityIdentifier("ReaderEPUBAppearance")
            .help("Appearance")
            .popover(isPresented: $showingAppearance, arrowEdge: appearanceArrowEdge) {
                appearanceMenu
                    #if os(iOS)
                    .presentationCompactAdaptation(.popover)
                    #endif
            }

            Button {
                showingAppearance = false
                toggleSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 32, height: 32)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Search in Book")
            .accessibilityIdentifier("ReaderEPUBSearch")
            .help("Search in Book")
        }
        .buttonStyle(.plain)
        .disabled(!session.ready)
        #if os(macOS)
        .modifier(ReaderPublicationToolbarGroup())
        #endif
    }

    private func selectionToolsMenu() -> some View {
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
                Button("加入收件箱", systemImage: "tray.and.arrow.down") { saveExcerpt(inbox: true) }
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
    }

    @ViewBuilder
    private var historyActions: some View {
        Button("Go Back", systemImage: "arrow.left") { session.navigate("back") }
            .disabled(!session.canGoBack)
        Button("Go Forward", systemImage: "arrow.right") { session.navigate("forward") }
            .disabled(!session.canGoForward)
    }

    private var appearanceMenu: some View {
        let settings = Binding(get: { appearance }, set: { settings in
            guard session.ready, appearance != settings else { return }
            appearance = settings
            session.applyAppearance(settings)
        })
        return ReaderWebAppearanceView(appearance: settings, fixed: session.fixed,
                                       isEPUB: book.format == .epub || edition != nil,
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
            let settings = await session.appearanceStore.load(for: book.generation,
                                                              epub: book.format == .epub || edition != nil)
            guard !Task.isCancelled else { return }
            appearance = settings
            let restored = initialPosition == nil || initialPosition == book.location ? onPositionRestored : nil
            await session.open(file: file, book: book, edition: edition, initialPosition: initialPosition,
                               appearance: appearance, includesCover: true, location: onLocation, restored: restored) { url in openURL(url) }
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
            toolbar.addBookmark = {
                let location = session.visiblePanBookmarkLocation()
                let title = location.flatMap { session.chapterTitle(for: $0) } ?? session.currentChapterTitle
                onAddBookmark(location, title, false)
            }
        }
        return toolbar
    }

    private var pageBookmarks: EBookPageBookmarks? {
        #if os(macOS)
        let supportsPageBookmarks = editsDesktopBookmarks
        let showsUnmarked = true
        #else
        let supportsPageBookmarks = UIDevice.current.userInterfaceIdiom == .pad && book.format == .epub
        let showsUnmarked = controls?.hidden != true && session.selectedLocation == nil
        #endif
        guard supportsPageBookmarks, isTabActive, session.ready, session.error == nil,
              !editingNote, !showingAppearance, !showingPublicationPanel,
              let toolbar = bookToolbar, let bookmarkPanel, let onAddBookmark else { return nil }
        return .init(bookmarks: bookmarkPanel.bookmarks, canChange: toolbar.canBookmark, showsUnmarked: showsUnmarked,
                     add: { location in
                         #if os(macOS)
                         controls?.show()
                         sidebarSection = .bookmarks
                         onAddBookmark(location, session.chapterTitle(for: location), true)
                         #else
                         onAddBookmark(location, session.chapterTitle(for: location), false)
                         #endif
                     }, remove: toolbar.removeBookmarks)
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
            session.acceptsPageArrows = active && !showingPublicationPanel
            if active, let controls {
                if hasIPadEPUBToolbar { controls.hide() }
                session.toggleReadingControls = { [weak controls] in controls?.toggle() }
            } else {
                session.toggleReadingControls = nil
            }
        }
        .onChange(of: sidebarSection) { _, section in
            if hasIPadEPUBToolbar && isTabActive && section == .ai { controls?.recordActivity() }
        }
        .onChange(of: showingPublicationPanel) { _, visible in session.acceptsPageArrows = isTabActive && !visible }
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
        .sheet(item: $lookup) { item in
            #if os(iOS)
            let theme = usesFullReader ? appearance.theme : nil
            ReaderDictionaryView(term: item.text, theme: theme)
                .preferredColorScheme(theme.map { $0 == .dark ? .dark : .light })
            #else
            ReaderDictionaryView(term: item.text)
            #endif
        }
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
                      defaultFilename: String(appLocalized: "\(book.title) Notes.md")) { result in
            notesExport = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("Book Note", isPresented: Binding(get: { editingNote && !usesFullReader },
                                                  set: { if !$0 { editingNote = false } })) {
            TextField("Note", text: $noteText)
            Button("Cancel", role: .cancel) {}
            Button("Save", action: saveBookNote)
        }
        .sheet(isPresented: Binding(get: { editingNote && usesFullReader },
                                    set: { if !$0 { editingNote = false } })) {
            if let mark = noteTarget {
                EBookNoteEditor(mark: mark, theme: appearance.theme, note: $noteText, save: saveBookNote)
                    .presentationSizing(.form)
                    .preferredColorScheme(appearance.theme == .dark ? .dark : .light)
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
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            return session.selectedDictionaryWord
        }
        #endif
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
            if !usesFullReader, let progress = session.progress {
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
                .padding(.top, usesFullReader ? 10 : 0)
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
                            if usesFullReader {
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
        if !usesFullReader { searchFocused = true }
    }

    private func publicationSearchPanel(_ native: EBookSession, close: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Text("Search Book")
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 60)
                .frame(maxWidth: .infinity, minHeight: 54)
                .accessibilityAddTraits(.isHeader)
                .overlay(alignment: .leading) {
                    if native.textIndex.unitCount > 0 {
                        ReaderSearchIndexMenu(session: native.textIndex, symbol: "ellipsis")
                            #if os(macOS)
                            .menuStyle(.button)
                            #endif
                            .menuIndicator(.hidden)
                            .buttonStyle(PublicationSearchButtonStyle())
                    }
                }
                .overlay(alignment: .trailing) {
                    Button("Close", systemImage: "xmark", action: close)
                        .labelStyle(.iconOnly)
                        .buttonStyle(PublicationSearchButtonStyle())
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 20)
                .padding(.top, 6)
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search in book", text: $query)
                    .focused($searchFocused)
                    #if os(iOS)
                    .submitLabel(.search)
                    #endif
                    .onSubmit {
                        submitPublicationSearch(query)
                        searchFocused = false
                    }
                if !query.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") {
                        query = ""
                        searchFocused = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(.quaternary, in: .capsule)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            ReaderSearchStatus(session: native.textIndex, showsIndexMenu: false)
                .padding(.horizontal, 20)
            Divider().padding(.horizontal, 20)

            if submittedSearchQuery == query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if native.textIndex.matches.isEmpty && !native.textIndex.isWorking && native.textIndex.error == nil {
                    ContentUnavailableView.search(text: query)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(native.textIndex.matches) { hit in
                                EBookSearchHitRow(session: native, hit: hit) {
                                    searchFocused = false
                                    native.openSearchHit(hit)
                                    close()
                                }
                                Divider()
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                    .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .task {
            if query.isEmpty { searchFocused = true }
        }
        .task(id: query) {
            let draft = query
            if !draft.isEmpty {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard !Task.isCancelled else { return }
            submitPublicationSearch(draft)
        }
        .onDisappear { searchFocused = false }
    }

    private func submitPublicationSearch(_ draft: String) {
        guard submittedSearchQuery != draft else { return }
        submittedSearchQuery = draft
        session.search(draft)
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
                        if usesFullReader {
                            ReaderPublicationRow(page: session.pageNumber(for: mark.location), date: mark.createdAt) {
                                ReaderBookMarkLabel(mark: mark, showsColor: true)
                            }
                        } else {
                            ReaderBookMarkLabel(mark: mark)
                        }
                    } menu: {
                        if saveReaderNoteExcerpt != nil {
                            Button("Add to Note", systemImage: "note.text") { saveExcerpt(mark: mark) }
                            Button("加入收件箱", systemImage: "tray.and.arrow.down") { saveExcerpt(mark: mark, inbox: true) }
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
        }
        .safeAreaInset(edge: .bottom) {
            if hasIPadEPUBToolbar, let export = publicationPopoverActions(.annotations) {
                HStack {
                    Spacer()
                    export
                }
                .padding(.vertical, 8)
            }
        }
        .frame(minWidth: 270, minHeight: 200)
    }

    private var excerptSelectionAction: ReaderAction<Void>? {
        guard isTabActive, saveReaderNoteExcerpt != nil else { return nil }
        return ReaderAction(owner: commandOwner) { _ in saveExcerpt() }
    }

    private func saveExcerpt(mark: ReaderTextMark? = nil, inbox: Bool = false) {
        guard isTabActive, let saveReaderNoteExcerpt else { return }
        let wordID = mark == nil ? session.menuWordID : nil
        Task {
            defer { session.dismissMenuWord(wordID) }
            do {
                let passage: ReaderAITextPassage?
                if let mark { passage = try await session.excerptPassage(for: mark) }
                else { passage = await session.aiSelectionPassage() }
                guard !Task.isCancelled, let passage, let target = passage.citation else { throw ReaderNoteError.invalidExcerpt }
                let draft = ReaderNoteExcerptDraft(book: book, revision: edition?.id, target: target, quote: passage.text,
                                                   annotationID: mark?.id)
                guard draft.isValid else { throw ReaderNoteError.invalidExcerpt }
                saveReaderNoteExcerpt((draft, appearance.theme, inbox))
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

    private var usesFullReader: Bool { ReaderPresentation.usesFullReader }

    private func saveBookNote() {
        guard var mark = noteTarget else { return }
        let note = String(noteText.prefix(4_000))
        if editingExistingNote {
            if note != mark.note { session.updateTextMark(mark.id, note: note, color: nil) }
        } else {
            if !usesFullReader || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                mark.note = note
                session.saveTextMark(mark)
            }
            if usesFullReader { session.dismissSelection() }
        }
        editingNote = false
    }

}

private struct EBookSearchHitRow: View {
    let session: EBookSession
    let hit: ReaderSearchHit
    let open: () -> Void
    @State private var offset: Int?

    var body: some View {
        let details = session.searchResultDetails(for: hit, offset: offset)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(details.chapter).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    if let page = details.page {
                        Text(page.formatted()).monospacedDigit().foregroundStyle(.secondary)
                            .accessibilityLabel("Page \(page)")
                    }
                }
                Text(excerpt)
                    .font(.system(.body, design: .serif))
                    .lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .padding(.vertical, 14)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .task(id: hit.id) {
            let resolvedOffset = await session.searchResultOffset(for: hit)
            if !Task.isCancelled { offset = resolvedOffset }
        }
    }

    private var excerpt: AttributedString {
        var result = AttributedString(hit.excerpt)
        let needle = hit.match.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !needle.isEmpty else { return result }
        var start = hit.excerpt.startIndex
        while let match = hit.excerpt.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive],
                                            range: start..<hit.excerpt.endIndex) {
            if let lower = AttributedString.Index(match.lowerBound, within: result),
               let upper = AttributedString.Index(match.upperBound, within: result) {
                result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            }
            start = match.upperBound
        }
        return result
    }
}

private struct EBookNoteEditor: View {
    let mark: ReaderTextMark
    let theme: ReaderWebAppearance.Theme
    @Binding var note: String
    let save: () -> Void
    @FocusState private var editorFocused: Bool

    var body: some View {
        let paper = Color(cgColor: EBookTypography.background(theme).systemColor)
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text(mark.createdAt, format: .dateTime.hour().minute())
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let quote = mark.location.quote, !quote.isEmpty {
                    Text(quote)
                        .font(.body)
                        .lineLimit(5)
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Color(cgColor: mark.color.epubColor(alpha: 0.75).systemColor))
                                .frame(width: 3)
                        }
                        .accessibilityLabel(Text("Selected Text"))
                        .accessibilityValue(Text(quote))
                }
                TextEditor(text: $note)
                    .focused($editorFocused)
                    .scrollContentBackground(.hidden)
                    .overlay(alignment: .topLeading) {
                        if note.isEmpty {
                            Text("Add a note…").foregroundStyle(.secondary)
                                .padding(.leading, 5).padding(.top, 8)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel(Text("Note"))
            }
            .padding(20)
            .background(paper)
            .navigationTitle("Note")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(paper, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            #else
            .frame(minWidth: 410, minHeight: 250)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: save) { Label("Save", systemImage: "checkmark").labelStyle(.iconOnly) }
                }
            }
        }
        .presentationBackground(paper)
        .task { editorFocused = true }
    }
}

struct ReaderDictionaryTerm: Identifiable {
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
                Text(definition ?? String(appLocalized: "No definition found in your dictionaries."))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }.padding().frame(width: 440, height: 260)
    }
}
#else
struct ReaderDictionaryView: UIViewControllerRepresentable {
    let term: String
    var theme: ReaderWebAppearance.Theme?

    func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        let controller = UIReferenceLibraryViewController(term: term)
        updateStyle(of: controller)
        return controller
    }

    func updateUIViewController(_ viewController: UIReferenceLibraryViewController, context: Context) {
        updateStyle(of: viewController)
    }

    private func updateStyle(of controller: UIReferenceLibraryViewController) {
        controller.overrideUserInterfaceStyle = theme.map { $0 == .dark ? .dark : .light } ?? .unspecified
    }
}
#endif
