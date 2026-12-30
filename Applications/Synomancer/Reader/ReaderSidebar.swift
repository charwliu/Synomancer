import EBookSystemRenderer
import EBookLayout
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

extension EnvironmentValues {
    @Entry var readerPublicationSelection: Binding<Set<String>>? = nil
    @Entry var readerPublicationPopover = false
}

struct ReaderPublicationDeletion {
    let ids: Set<String>
    let remove: @MainActor (Set<String>) async throws -> Void
}

enum ReaderSidebarSection: String, CaseIterable, Identifiable {
    case contents, bookmarks, annotations, ai, pages, search

    var id: Self { self }

    var isPublicationNavigation: Bool {
        self == .contents || self == .bookmarks || self == .annotations
    }

    var title: String {
        switch self {
        case .contents: String(appLocalized: "Contents")
        case .bookmarks: String(appLocalized: "Bookmarks")
        case .annotations: String(appLocalized: "Annotations")
        case .ai: String(appLocalized: "AI")
        case .pages: String(appLocalized: "Pages")
        case .search: String(appLocalized: "Search")
        }
    }

    var icon: String {
        switch self {
        case .contents: "list.bullet.indent"
        case .bookmarks: "bookmark"
        case .annotations: "highlighter"
        case .ai: "sparkles"
        case .pages: "rectangle.grid.2x2"
        case .search: "magnifyingglass"
        }
    }
}

#if os(macOS)
extension ReaderSidebarSection {
    var isPDFNavigation: Bool { isPublicationNavigation || self == .pages }

    var publicationPanelTitle: LocalizedStringKey {
        switch self {
        case .contents: "Table of Contents"
        case .bookmarks: "Bookmarks"
        case .annotations: "Highlights & Notes"
        default: LocalizedStringKey(title)
        }
    }

    var publicationPanelIcon: String {
        switch self {
        case .contents: "list.bullet"
        case .bookmarks: "book.closed"
        case .annotations: "note.text"
        default: icon
        }
    }
}
#endif

struct ReaderSidebarToggle: View {
    @Binding var section: ReaderSidebarSection?
    var defaultSection: ReaderSidebarSection = .contents

    var body: some View {
        Button("Reader Sidebar", systemImage: "sidebar.trailing") {
            section = section == nil ? defaultSection : nil
        }
        .accessibilityValue(section?.title ?? String(appLocalized: "Hidden"))
        .help(section == nil ? "Show Reader Sidebar" : "Hide Reader Sidebar")
    }
}

struct ReaderSearchStatus: View {
    let session: ReaderSearchSession
    var showsIndexMenu = true

    var body: some View {
        if session.unitCount > 0,
           showsIndexMenu || session.isWorking || session.error != nil || session.indexedUnits < session.unitCount || session.wasLimited {
            HStack {
                if session.isWorking {
                    ProgressView().controlSize(.small)
                }
                if let message = session.error {
                    Text(message).foregroundStyle(.secondary).lineLimit(3)
                } else if session.indexedUnits < session.unitCount {
                    Text("Partial results · \(session.indexedUnits) of \(session.unitCount) indexed")
                        .foregroundStyle(.secondary)
                } else if session.wasLimited {
                    Text("Showing the first \(ReaderSearchSession.resultLimit) matches")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if showsIndexMenu { ReaderSearchIndexMenu(session: session) }
            }
            .font(.caption)
        }
    }
}

struct ReaderSearchIndexMenu: View {
    let session: ReaderSearchSession
    var symbol = "ellipsis.circle"

    var body: some View {
        Menu {
            Button("Rebuild Search Index", action: session.rebuild)
            Button("Clear Search Index", action: session.clearIndex)
        } label: {
            Label("Search Index", systemImage: symbol).labelStyle(.iconOnly)
        }
        .help("Search Index")
    }
}

struct ReaderSidebarLayout<Reader: View, Panel: View, Tools: View>: View {
    @Binding var section: ReaderSidebarSection?
    let sections: [ReaderSidebarSection]
    var publicationTitle: String? = nil
    var publicationTheme: ReaderWebAppearance.Theme = .light
    var isEPUB = false
    var publicationPosition: String? = nil
    var publicationDeletion: ((ReaderSidebarSection) -> ReaderPublicationDeletion?)? = nil
    var publicationSearch = false
    var showsPublicationNavigationButtons = true
    var showsPublicationBackButton = false
    var showsPublicationTabStrip = true
    var showsPublicationBookmarkButton = true
    var showsPublicationHeaderBookmarkButton = true
    var usesPublicationPopovers = false
    var spreadChapterTitle: String? = nil
    var currentChapterTitle: String? = nil
    var publicationReadingStatus: String? = nil
    var usesFullReader = false
    var usesGroupedDocumentToolbar = false
    var documentToolOptions: AnyView? = nil
    var documentSidebarActions: ((ReaderSidebarSection) -> AnyView?)? = nil
    var documentProperties: AnyView? = nil
    var publishesSplitToolbar = true
    var publicationPopoverActions: ((ReaderSidebarSection) -> AnyView?)? = nil
    var publicationAI: AnyView? = nil
    @ViewBuilder let reader: () -> Reader
    @ViewBuilder let panel: (ReaderSidebarSection, @escaping () -> Void) -> Panel
    @ViewBuilder let tools: () -> Tools
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerTabBar) private var tabBar
    @Environment(\.readerBookToolbar) private var bookToolbar
    @Environment(\.readerNavigationToggle) private var navigationToggle
    @Environment(\.readerControls) private var controls
    @Environment(\.layoutDirection) private var layoutDirection
    #if os(macOS)
    @Environment(\.readerPDFPane) private var pane
    @Environment(\.readerPDFToolbarVisible) private var pdfToolbarVisible
    @Environment(\.readerPDFUsesSharedToolbar) private var usesSharedPDFToolbar
    @Environment(\.readerPDFSidebarInsets) private var pdfSidebarInsets
    @Environment(\.readerPDFComparisonMenu) private var comparisonMenu
    @Environment(\.readerUsesNativeEbookTitlebar) private var usesNativeEbookTitlebar
    private var pdfSidebarInsetsChanged: ((PDFSidebarInsets) -> Void)?
    private var toolbarPosition: ReaderPDFToolbarPosition = .top
    #endif
    @State private var size = CGSize.zero
    @State private var regularWidth: CGFloat?
    @State private var landscapeAIWidth: CGFloat?
    #if os(macOS)
    private var chatWidth = ReaderChatSidebarWidth(ai: true)
    private var propertyWidth = ReaderChatSidebarWidth()
    private var documentShowsAI = false
    #endif
    #if os(macOS)
    @State private var adjustment: CGFloat = 0
    #else
    @GestureState private var adjustment: CGFloat = 0
    #endif

    private var width: CGFloat { size.width }
    #if os(iOS)
    @State private var readerViewport: CGSize?
    @State private var lastTopInset: CGFloat = 0
    @State private var currentTopInset: CGFloat = 0
    @State private var curlRegion = ReaderCurlRegion()
    #endif

    private var docksAIBelowReader: Bool {
        #if os(iOS)
        let viewport = readerViewport ?? size
        return section == .ai && UIDevice.current.userInterfaceIdiom == .pad && viewport.height > viewport.width
        #else
        false
        #endif
    }

    private var bottomChatHeight: CGFloat? {
        #if os(iOS)
        guard docksAIBelowReader else { return nil }
        // Keep the divider fixed while the status bar disappears and returns.
        let reserved = isEPUB && currentTopInset == 0 ? lastTopInset : 0
        return max(0, size.height - reserved) / 3
        #else
        nil
        #endif
    }

    private var usesLandscapeAIWidth: Bool {
        #if os(iOS)
        section == .ai && UIDevice.current.userInterfaceIdiom == .pad && !docksAIBelowReader
        #else
        false
        #endif
    }

    private var preferredWidth: CGFloat? {
        get { usesLandscapeAIWidth ? landscapeAIWidth : regularWidth }
        nonmutating set {
            if usesLandscapeAIWidth { landscapeAIWidth = newValue }
            else { regularWidth = newValue }
        }
    }

    private var baseWidth: CGFloat {
        if let preferredWidth { return clamped(preferredWidth) }
        #if os(iOS)
        if usesLandscapeAIWidth && isEPUB, let viewport = readerViewport {
            // The window's short edge is the full reading width after rotating to portrait.
            return clamped(width - viewport.height - resizeHandleOutset)
        }
        #endif
        return clamped(usesLandscapeAIWidth ? width / 2 : min(350, width * 0.32))
    }
    private var sidebarWidth: CGFloat { clamped(baseWidth + adjustment) }
    private var resizeHandleWidth: CGFloat {
        #if os(macOS)
        ReaderSidebarResizeInput.hitWidth
        #else
        10
        #endif
    }

    private var resizeHandleOverlap: CGFloat {
        #if os(macOS)
        resizeHandleWidth / 2
        #else
        0
        #endif
    }

    private var resizeHandleOutset: CGFloat { resizeHandleWidth - resizeHandleOverlap }

    private var isVisible: Bool {
        #if os(macOS)
        pane?.isVisible ?? isActive
        #else
        isActive
        #endif
    }

    private var usesLeadingDocumentPanel: Bool {
        #if os(macOS)
        usesGroupedDocumentToolbar && (!usesFullReader || section?.isPDFNavigation == true)
        #else
        false
        #endif
    }

    private var controlsVisible: Bool { isActive && controls?.hidden != true }
    private var showsNativeEbookToolbar: Bool {
        #if os(macOS)
        usesNativeEbookTitlebar && publicationTitle != nil
        #else
        false
        #endif
    }

    private var showsLocalPanel: Bool {
        #if os(macOS)
        pane == nil
        #else
        true
        #endif
    }

    private var placesDocumentToolbarAboveColumns: Bool {
        #if os(macOS)
        usesGroupedDocumentToolbar
        #else
        false
        #endif
    }

    #if os(macOS)
    func reportingPDFSidebarInsets(to report: @escaping (PDFSidebarInsets) -> Void,
                                   toolbarPosition: ReaderPDFToolbarPosition, showsAI: Bool) -> Self {
        var layout = self
        layout.pdfSidebarInsetsChanged = report
        layout.toolbarPosition = toolbarPosition
        layout.documentShowsAI = showsAI
        return layout
    }

    private var pdfReaderColumn: some View {
        let modeTools = isActive && publishesSplitToolbar ? documentToolOptions : nil
        let localSection = showsLocalPanel && isVisible && width > 0 ? section : nil
        let leadingSection = usesLeadingDocumentPanel ? localSection : nil
        let trailingSection = usesLeadingDocumentPanel ? nil : localSection
        let properties = isVisible && width > 0 ? documentProperties : nil
        let panelWidth = documentShowsAI ? chatWidth : propertyWidth
        var insets = pdfSidebarInsets
        if leadingSection != nil { insets.leading = sidebarWidth + resizeHandleOutset }
        if trailingSection != nil { insets.trailing += sidebarWidth + resizeHandleOutset }
        if properties != nil { insets.trailing += panelWidth.width(in: width) }

        return readerColumn
            .environment(\.layoutDirection, layoutDirection)
            // Reserve space in the document only. Panels continue to the main toolbar.
            .padding(toolbarPosition.edge, modeTools == nil ? 0 : ReaderPDFToolbarPosition.thickness)
            .overlay(alignment: toolbarPosition.alignment) {
                modeTools
                    .padding(.leading, insets.leading)
                    .padding(.trailing, insets.trailing)
            }
            .onChange(of: insets, initial: true) { _, insets in pdfSidebarInsetsChanged?(insets) }
            .overlay(alignment: .leading) {
                if let leadingSection {
                    panelColumn(leadingSection, leading: true)
                        .background { ReaderPDFOverlayRegion().accessibilityHidden(true) }
                }
            }
            .overlay(alignment: .trailing) {
                HStack(spacing: 0) {
                    if let properties {
                        panelWidth.column(in: width) { properties }
                            .background(Color(nsColor: .windowBackgroundColor), ignoresSafeAreaEdges: [])
                            .clipped()
                    }
                    if let trailingSection { panelColumn(trailingSection, leading: false) }
                }
                .background { ReaderPDFOverlayRegion().accessibilityHidden(true) }
            }
    }
    #endif

    private var showsPublicationNavigator: Bool {
        usesFullReader && isVisible && publicationTitle != nil && section?.isPublicationNavigation == true
    }

    private var showsPublicationSearch: Bool {
        publicationSearch && isVisible && section == .search
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if placesDocumentToolbarAboveColumns && isActive && !usesSharedPDFToolbar {
                documentToolbar(statusBarInset: 0)
                    .frame(height: pdfToolbarVisible ? nil : 0)
                    .clipped()
                    .allowsHitTesting(pdfToolbarVisible)
                    .accessibilityHidden(!pdfToolbarVisible)
            }
            #endif
            #if os(macOS)
            if placesDocumentToolbarAboveColumns {
                pdfReaderColumn
            } else {
                readerAndPanels
            }
            #else
            readerAndPanels
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.layoutDirection, .leftToRight)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { top in
            currentTopInset = top
            if top > 0 { lastTopInset = top }
        }
        // Include the status and home indicator areas so toggling chrome or the keyboard
        // does not change the landscape text width. Portrait chat still uses available height.
        .background {
            Color.clear
                .onGeometryChange(for: CGSize.self) { $0.size } action: { readerViewport = $0 }
                .ignoresSafeArea(isEPUB ? .all : .keyboard, edges: .vertical)
        }
        #endif
        #if os(macOS)
        .preference(key: ReaderPDFSplitToolbar.self, value: publishesSplitToolbar && usesSharedPDFToolbar
                    && placesDocumentToolbarAboveColumns && isVisible
                    ? [(pane?.side ?? .primary): AnyView(documentToolbar(statusBarInset: 0))] : [:])
        .preference(key: ReaderPDFSplitNavigation.self, value: splitNavigation)
        #endif
        .overlay {
            if showsPublicationNavigator, !usesPublicationPopovers, let publicationTitle, let current = section {
                ReaderPublicationNavigator(title: publicationTitle, position: publicationPosition,
                                           deletion: publicationDeletion?(current),
                                           sections: sections.filter(\.isPublicationNavigation),
                                           current: current, select: { section = $0 }, close: { section = nil }) {
                    panel(current) { if section == current { section = nil } }
                }
                .environment(\.layoutDirection, layoutDirection)
                .environment(\.colorScheme, publicationTheme == .dark ? .dark : .light)
            } else if showsPublicationSearch {
                ReaderPublicationPanel(close: { section = nil }) {
                    panel(.search) { if section == .search { section = nil } }
                }
                .environment(\.layoutDirection, layoutDirection)
                .environment(\.colorScheme, publicationTheme == .dark ? .dark : .light)
                .accessibilityIdentifier("ReaderPublicationSearch")
            }
        }
        #if os(macOS)
        .preference(key: ReaderEbookToolbarTheme.self,
                    value: showsNativeEbookToolbar && isActive ? publicationTheme : nil)
        .toolbar {
            if showsNativeEbookToolbar, let publicationTitle, isActive {
                ToolbarItem(placement: .navigation) {
                    nativeEbookToolbarItem { publicationNavigation }
                        .accessibilityIdentifier("ReaderEbookWindowNavigation")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .principal) {
                    nativeEbookToolbarItem {
                        VStack(spacing: 1) {
                            Text(publicationTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
                            if let currentChapterTitle, !currentChapterTitle.isEmpty, currentChapterTitle != publicationTitle {
                                Text(currentChapterTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .accessibilityIdentifier("ReaderEbookWindowToolbar")
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .primaryAction) {
                    nativeEbookToolbarItem { publicationTools }
                        .accessibilityIdentifier("ReaderEbookWindowTools")
                }
                .sharedBackgroundVisibility(.hidden)
            } else if !usesFullReader, !placesDocumentToolbarAboveColumns, isActive {
                ToolbarItem(placement: .primaryAction) {
                    ReaderWindowToolbarStrip {
                        if publicationTitle != nil {
                            HStack(spacing: 12) {
                                publicationNavigation
                                publicationTools
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .menuIndicator(.hidden)
                        } else {
                            toolbarItems
                        }
                    }
                    .environment(\.readerWindowWidth, max(300, width * 0.78))
                    .opacity(controlsVisible ? 1 : 0)
                    .disabled(!controlsVisible)
                    .allowsHitTesting(controlsVisible)
                    .accessibilityHidden(!controlsVisible)
                }
            }
        }
        #endif
    }

    #if os(macOS)
    private func nativeEbookToolbarItem<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .foregroundStyle(Color(cgColor: EBookTypography.foreground(publicationTheme).systemColor))
            .environment(\.colorScheme, publicationTheme == .dark ? .dark : .light)
            .readerTitlebarControls()
            .opacity(controlsVisible ? 1 : 0)
            .disabled(!controlsVisible)
            .allowsHitTesting(controlsVisible)
            .accessibilityHidden(!controlsVisible)
    }
    #endif

    private var readerAndPanels: some View {
        #if os(iOS)
        // Keep the reader and conversation alive when rotating the iPad.
        let layout = docksAIBelowReader ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        #else
        let layout = HStackLayout(spacing: 0)
        #endif
        return layout {
            readerColumn
                #if os(iOS)
                .environment(\.readerCurlRegion, isEPUB && section == .ai ? curlRegion : nil)
                .background {
                    if isEPUB && section == .ai {
                        ReaderCurlRegionMarker(region: curlRegion).allowsHitTesting(false)
                    }
                }
                #endif
                .environment(\.layoutDirection, layoutDirection)
                .accessibilityHidden((showsPublicationNavigator && !usesPublicationPopovers) || showsPublicationSearch)
            if showsLocalPanel, let section, isVisible, width > 0,
               !showsPublicationNavigator, !showsPublicationSearch {
                panelColumn(section, leading: false)
            }
        }
    }

    @ViewBuilder
    private var readerColumn: some View {
        if usesFullReader {
            if let publicationTitle {
                withStableTopInset { statusBarInset in
                    VStack(spacing: 0) {
                        if !showsNativeEbookToolbar { publicationHeader(publicationTitle) }
                        reader()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            #if os(iOS)
                            .overlay(alignment: .top) {
                                if showsPublicationTabStrip, controlsVisible, let tabBar { tabBar }
                            }
                            #endif
                    }
                    .padding(.top, statusBarInset)
                    #if os(macOS)
                    .background(publicationChromeBackground, ignoresSafeAreaEdges: controls?.hidden == true ? .vertical : .bottom)
                    #else
                    .background(publicationChromeBackground, ignoresSafeAreaEdges: .vertical)
                    #endif
                }
            } else if usesGroupedDocumentToolbar {
                withStableTopInset { statusBarInset in
                    reader()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay(alignment: .top) {
                            if controlsVisible && !placesDocumentToolbarAboveColumns {
                                documentToolbar(statusBarInset: statusBarInset)
                            }
                        }
                        .overlay(alignment: .top) {
                            if isActive, let feedback = bookToolbar?.bookmarkFeedback {
                                Text(feedback.title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(controlsVisible && statusBarInset > 0 ? Color.primary : Color.white)
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)
                                    .background {
                                        if !controlsVisible || statusBarInset == 0 {
                                            Capsule().fill(.black.opacity(0.72))
                                        }
                                    }
                                    .padding(.top, statusBarInset == 0 ? ReaderPresentation.toolbarHeight + 4 : 0)
                                    .frame(height: statusBarInset > 0 ? statusBarInset : nil)
                                    .allowsHitTesting(false)
                                    .accessibilityIdentifier("ReaderPDFBookmarkFeedback")
                            }
                        }
                        .background(.background, ignoresSafeAreaEdges: .vertical)
                }
            } else {
                reader()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .overlay(alignment: .topLeading) {
                        VStack(alignment: .leading, spacing: 0) { readerHeader }
                    }
                    .background(.background, ignoresSafeAreaEdges: .top)
            }
        } else {
            #if os(iOS)
            VStack(spacing: 0) {
                readerHeader
                reader().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            #else
            reader().frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
    }

    @ViewBuilder
    private func withStableTopInset<Content: View>(@ViewBuilder content: @escaping (CGFloat) -> Content) -> some View {
        #if os(iOS)
        ReaderStabilizedTopSafeArea(revealControls: isActive && (isEPUB || usesGroupedDocumentToolbar), content: content)
        #else
        content(0)
        #endif
    }

    @ViewBuilder
    private var readerHeader: some View {
        if let publicationTitle, isActive {
            publicationHeader(publicationTitle)
        } else if controlsVisible {
            toolbar
            #if os(iOS)
            if let tabBar { tabBar }
            #endif
        }
    }

    private var pinsEPUBHeader: Bool {
        #if os(iOS)
        usesFullReader && isEPUB && UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    private func publicationHeader(_ title: String) -> some View {
        let feedback = usesFullReader && isActive ? bookToolbar?.bookmarkFeedback?.title : nil
        let status = feedback ?? (controlsVisible ? publicationReadingStatus : nil)
        let leadingTitle = spreadChapterTitle == nil ? status ?? title : title
        let trailingTitle = spreadChapterTitle.map { status ?? $0 }
        let leadingControls = publicationNavigation
            .opacity(controlsVisible ? 1 : 0)
            .allowsHitTesting(controlsVisible)
            .accessibilityHidden(!controlsVisible)
        let trailingControls = publicationTools
            .opacity(controlsVisible ? 1 : 0)
            .allowsHitTesting(controlsVisible)
            .accessibilityHidden(!controlsVisible)
        return Group {
            if usesFullReader || controlsVisible {
                ViewThatFits(in: .horizontal) {
                    if pinsEPUBHeader {
                        // Measure only the controls when choosing the layout. A transient
                        // book title in place of the page count must not select the scroll view.
                        ReaderSpreadTitlebarLayout(fitsNarrowWindows: true, pinsTitles: true) {
                            leadingControls
                            publicationPageTitle(leadingTitle).monospacedDigit()
                            if let trailingTitle { publicationPageTitle(trailingTitle).monospacedDigit() }
                            trailingControls
                        }
                        .transaction { $0.animation = nil }
                    } else if let trailingTitle {
                        ReaderSpreadTitlebarLayout(fitsNarrowWindows: usesPublicationPopovers) {
                            leadingControls
                            publicationPageTitle(leadingTitle)
                            publicationPageTitle(trailingTitle)
                            trailingControls
                        }
                    } else {
                        HStack(spacing: 12) {
                            leadingControls
                            publicationPageTitle(leadingTitle)
                                .frame(maxWidth: .infinity)
                            trailingControls
                        }
                    }
                    if !usesPublicationPopovers && showsPublicationBookmarkButton {
                        HStack(spacing: 12) {
                            ScrollView(.horizontal) {
                                HStack(spacing: 12) {
                                    leadingControls
                                    publicationPageTitle(leadingTitle)
                                    if let trailingTitle { publicationPageTitle(trailingTitle) }
                                    publicationActions
                                        .opacity(controlsVisible ? 1 : 0)
                                        .allowsHitTesting(controlsVisible)
                                        .accessibilityHidden(!controlsVisible)
                                }
                                .environment(\.layoutDirection, trailingTitle == nil ? layoutDirection : .leftToRight)
                            }
                            .scrollIndicators(.hidden)
                            if let publicationAI {
                                publicationAI.fixedSize()
                                    .opacity(controlsVisible ? 1 : 0)
                                    .allowsHitTesting(controlsVisible)
                                    .accessibilityHidden(!controlsVisible)
                            }
                        }
                    } else {
                        HStack(spacing: 12) {
                            leadingControls.fixedSize()
                            HStack(spacing: 12) {
                                publicationPageTitle(leadingTitle)
                                    .frame(maxWidth: .infinity)
                                if let trailingTitle {
                                    publicationPageTitle(trailingTitle)
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            .environment(\.layoutDirection, trailingTitle == nil ? layoutDirection : .leftToRight)
                            trailingControls.fixedSize()
                        }
                    }
                }
                .overlay(alignment: .trailing) {
                    if usesFullReader, showsPublicationBookmarkButton, showsPublicationHeaderBookmarkButton,
                       isActive, !controlsVisible,
                       let bookToolbar, bookToolbar.isBookmarked {
                        bookToolbar.bookmarkButton(round: true, immersive: true)
                    }
                }
                .accessibilityIdentifier(controlsVisible ? "ReaderToolbar" : "ReaderPublicationHeader")
            } else {
                HStack(spacing: 12) {
                    publicationPageTitle(title)
                        .frame(maxWidth: .infinity)
                    if let spreadChapterTitle {
                        publicationPageTitle(spreadChapterTitle)
                            .frame(maxWidth: .infinity)
                    }
                }
                .environment(\.layoutDirection, .leftToRight)
            }
        }
        .font(.subheadline)
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
        .frame(height: usesFullReader ? ReaderPresentation.toolbarHeight : 44)
        .foregroundStyle(publicationTheme == .dark ? Color.white : Color.black)
        .background(publicationChromeBackground)
        #if os(macOS)
        .onHover { hovering in
            if hovering, usesPublicationPopovers, isActive, controls?.hidden == true { controls?.show() }
        }
        #endif
    }

    private func publicationPageTitle(_ title: String) -> some View {
        Text(title).lineLimit(1).foregroundStyle(.secondary)
    }

    private var publicationChromeBackground: Color {
        switch publicationTheme {
        case .light: .white
        case .paper: Color(red: 0.98, green: 0.94, blue: 0.85)
        case .dark: Color(white: 0.10)
        }
    }
    private var publicationNavigation: some View {
        let ink: Color = publicationTheme == .dark ? .white : .black
        return HStack(spacing: 12) {
            if showsPublicationBackButton {
                #if os(iOS)
                if let tabBar {
                    ReaderPublicationExitButton(tabBar: tabBar)
                    if !showsPublicationTabStrip && !tabBar.standalone { tabBar.navigationMenu }
                }
                #endif
            } else {
                if let tabBar, !tabBar.standalone { tabBar.navigationMenu }
                if let navigationToggle { navigationToggle }
            }
            if showsPublicationNavigationButtons {
                ForEach(sections.filter { $0 != .ai }) { item in
                    Button(item.title, systemImage: item.icon) { section = section == item ? nil : item }
                        .foregroundStyle(section == item ? Color.accentColor : ink)
                        .accessibilityAddTraits(section == item ? .isSelected : [])
                        .accessibilityIdentifier("ReaderEPUBNavigator-\(item.rawValue)")
                }
            }
            #if os(macOS)
            if usesPublicationPopovers { publicationPopoverButtons }
            #endif
        }
    }

    #if os(macOS)
    private var publicationPopoverButtons: some View {
        HStack(spacing: 3) {
            ForEach(sections.filter(\.isPublicationNavigation)) { item in
                Button {
                    section = section == item ? nil : item
                } label: {
                    Image(systemName: item.publicationPanelIcon)
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 32, height: 32)
                        .background(section == item ? Color.primary.opacity(0.10) : .clear, in: .rect(cornerRadius: 7))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(item.publicationPanelTitle))
                .accessibilityAddTraits(section == item ? .isSelected : [])
                .accessibilityIdentifier("ReaderEPUBNavigator-\(item.rawValue)")
                .help(Text(item.publicationPanelTitle))
                .popover(isPresented: Binding(
                    get: { controlsVisible && section == item },
                    set: { if !$0, section == item { section = nil } }
                ), arrowEdge: .bottom) {
                    ReaderPublicationNavigator(title: "", position: nil,
                                               deletion: publicationDeletion?(item), sections: [],
                                               current: item, select: { section = $0 }, close: { section = nil },
                                               popoverTheme: publicationTheme, popoverActions: publicationPopoverActions?(item)) {
                        panel(item) { if section == item { section = nil } }
                    }
                    .frame(width: min(320, max(240, width - 32)),
                           height: min(item == .annotations ? 460 : 620, max(210, size.height - 76)))
                    .environment(\.layoutDirection, layoutDirection)
                    .environment(\.colorScheme, publicationTheme == .dark ? .dark : .light)
                    .environment(\.readerPublicationPopover, true)
                }
            }
        }
        .modifier(ReaderPublicationToolbarGroup())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Book Navigation")
    }
    #endif

    private var publicationTools: some View {
        HStack(spacing: 12) {
            publicationActions
            if let publicationAI { publicationAI }
        }
    }

    private var publicationActions: some View {
        HStack(spacing: 12) {
            tools()
            if !pinsEPUBHeader, let bookToolbar {
                if usesFullReader {
                    bookToolbar.otherActions
                    if showsPublicationBookmarkButton && showsPublicationHeaderBookmarkButton {
                        bookToolbar.bookmarkButton(round: true)
                    }
                } else {
                    bookToolbar
                }
            }
        }
    }

    private var toolbar: some View {
        let grouped = usesGroupedDocumentToolbar && (usesFullReader || placesDocumentToolbarAboveColumns)
        return Group {
            if grouped {
                tools()
            } else {
                ViewThatFits(in: .horizontal) {
                    toolbarItems
                    ScrollView(.horizontal) { toolbarItems }
                        .scrollIndicators(.hidden)
                        .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .frame(height: grouped ? ReaderPresentation.toolbarHeight : nil)
        .fixedSize(horizontal: false, vertical: true)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("ReaderToolbar")
    }

    private func documentToolbar(statusBarInset: CGFloat) -> some View {
        VStack(spacing: 0) {
            toolbar
            #if os(iOS)
            documentToolOptions
            if let tabBar { tabBar }
            #endif
        }
        .padding(.top, statusBarInset)
        .background(alignment: .top) {
            Rectangle().fill(.bar).frame(height: statusBarInset)
        }
    }

    private var toolbarItems: some View {
        HStack(spacing: 10) {
            #if os(iOS)
            if let tabBar {
                if tabBar.showsLibraryTab {
                    Button("Library", systemImage: "chevron.left") { tabBar.select(.library) }
                } else {
                    ReaderPublicationExitButton(tabBar: tabBar, followsTheme: usesGroupedDocumentToolbar)
                }
            }
            #endif
            if let navigationToggle { navigationToggle }
            if let bookToolbar { bookToolbar }
            tools()
            #if os(macOS)
            if let comparisonMenu { comparisonMenu }
            #endif
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private func panelColumn(_ current: ReaderSidebarSection, leading: Bool) -> some View {
        #if os(macOS)
        if current == .ai {
            chatColumn(close: { section = nil })
        } else {
            regularPanelColumn(current, leading: leading)
        }
        #else
        regularPanelColumn(current, leading: leading)
        #endif
    }

    @ViewBuilder
    private func regularPanelColumn(_ current: ReaderSidebarSection, leading: Bool) -> some View {
        // Center the grip on the panel edge so the divider and both hit-test halves share one boundary.
        let column = HStack(spacing: -resizeHandleOverlap) {
            if !leading && !docksAIBelowReader { resizeHandle(leading: false) }
            panelView(current, close: { section = nil },
                      showsSections: showsPanelSections(current), compact: docksAIBelowReader ? false : nil)
                .frame(width: docksAIBelowReader ? nil : sidebarWidth,
                       height: bottomChatHeight)
                .overlay(alignment: .top) {
                    if docksAIBelowReader { Divider() }
                }
            if leading { resizeHandle(leading: true) }
        }
        if current == .ai, publicationTitle != nil, usesFullReader {
            column
                .background(.background, ignoresSafeAreaEdges: .vertical)
                .backgroundStyle(Color(cgColor: EBookTypography.background(publicationTheme).systemColor))
                .environment(\.colorScheme, publicationTheme == .dark ? .dark : .light)
        } else {
            column
        }
    }

    #if os(macOS)
    private func chatColumn(close: @escaping () -> Void) -> some View {
        chatWidth.column(in: width) {
            panelView(.ai, close: close, showsSections: false)
        }
        .backgroundStyle(Color(cgColor: EBookTypography.background(publicationTheme).systemColor))
        .environment(\.colorScheme, publicationTheme == .dark ? .dark : .light)
    }
    #endif

    private func showsPanelSections(_ current: ReaderSidebarSection) -> Bool {
        #if os(macOS)
        if usesGroupedDocumentToolbar { return current.isPDFNavigation }
        #endif
        return showsPanelNavigation(current)
    }

    private func showsPanelNavigation(_ current: ReaderSidebarSection) -> Bool {
        guard current == .ai else { return true }
        #if os(iOS)
        // On iPad the trailing AI toolbar button both opens and closes this panel.
        if UIDevice.current.userInterfaceIdiom == .pad { return false }
        #endif
        return showsPublicationNavigationButtons
    }

    #if os(macOS)
    private var splitNavigation: [ReaderPDFSplitFocus.Side: AnyView] {
        guard let pane, pane.isReading, let section else { return [:] }
        return [pane.side: AnyView(panelView(section, close: { self.section = nil },
                                             showsSections: showsPanelSections(section), compact: false))]
    }
    #endif

    private func panelView(_ current: ReaderSidebarSection, close: @escaping () -> Void,
                           showsSections: Bool, compact: Bool? = nil) -> some View {
        let narrow = compact ?? (sidebarWidth < 210)
        return Group {
            #if os(iOS)
            if current == .ai, UIDevice.current.userInterfaceIdiom == .pad {
                GeometryReader { geometry in
                    let top = geometry.safeAreaInsets.top
                    // Reserve the trailing end of the system row for battery and network icons.
                    let fits = (20...40).contains(top) && geometry.size.width >= 248
                        && geometry.frame(in: .global).minX >= 240
                    sidebar(current, close: close, showsSections: showsSections, compact: narrow,
                            titleInset: fits ? top : 0)
                }
            } else {
                sidebar(current, close: close, showsSections: showsSections, compact: narrow)
            }
            #else
            sidebar(current, close: close, showsSections: showsSections, compact: narrow)
            #endif
        }
            .frame(maxHeight: .infinity, alignment: .top)
            .background(.background, ignoresSafeAreaEdges: .vertical)
            .environment(\.layoutDirection, layoutDirection)
    }

    private func resizeHandle(leading: Bool) -> some View {
        let direction: CGFloat = leading ? 1 : -1
        let line = Rectangle().fill(.quaternary)
            .frame(width: 1)
            .ignoresSafeArea(.container, edges: .vertical)
            .frame(width: resizeHandleWidth)
            .contentShape(.rect)
        #if os(macOS)
        let handle = line.overlay {
            ReaderSidebarResizeInput(
                directions: ReaderSidebarResizeInput.directions(at: sidebarWidth, growsToRight: leading, clamp: clamped),
                update: { adjustment = direction * $0 }, finish: { translation in
                    adjustment = 0
                    if let translation { preferredWidth = clamped(baseWidth + direction * translation) }
                })
        }
        #else
        let handle = line
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($adjustment) { value, offset, _ in offset = direction * value.translation.width }
                .onEnded { value in preferredWidth = clamped(baseWidth + direction * value.translation.width) })
        #endif
        return handle
            .zIndex(1)
            .accessibilityLabel("Reader Sidebar Width")
            .accessibilityValue("\(Int(sidebarWidth))")
            .accessibilityAdjustableAction { direction in
                if direction == .increment { preferredWidth = clamped(baseWidth + 24) }
                if direction == .decrement { preferredWidth = clamped(baseWidth - 24) }
            }
    }

    private func sidebar(_ current: ReaderSidebarSection, close: @escaping () -> Void,
                         showsSections: Bool, compact: Bool, titleInset: CGFloat = 0) -> some View {
        let selected = Binding<ReaderSidebarSection?>(
            get: { section.flatMap { sections.contains($0) ? $0 : nil } },
            set: { if let value = $0 { section = value } }
        )
        return VStack(spacing: 0) {
            if !placesDocumentToolbarAboveColumns || current != .search {
                if titleInset > 0 {
                    Label(current.title, systemImage: current.icon)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.layoutDirection, .leftToRight)
                        .frame(height: titleInset)
                        .padding(.top, -titleInset)
                        .allowsHitTesting(false)
                } else if placesDocumentToolbarAboveColumns && (current.isPublicationNavigation || current == .pages) {
                    documentSidebarHeader(current, selection: selected)
                } else {
                    sidebarHeader(current, compact: compact, showsSections: showsSections, close: close)
                    if !compact && showsSections {
                        Picker("Reader Sections", selection: selected) {
                            ForEach(sections) { item in
                                Image(systemName: item.icon).accessibilityLabel(item.title).help(item.title).tag(Optional(item))
                            }
                        }
                        .pickerStyle(.segmented)
                        .padding(10)
                    }
                }
                Divider()
            }
            panel(current) {}
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReaderSidebar")
    }

    private func documentSidebarHeader(_ current: ReaderSidebarSection, selection: Binding<ReaderSidebarSection?>) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 2) {
                ForEach(sections) { item in
                    Button {
                        selection.wrappedValue = item
                    } label: {
                        Image(systemName: documentSectionIcon(item, selected: current == item))
                            .frame(maxWidth: .infinity, minHeight: 27)
                            .contentShape(.rect)
                            .background(current == item ? Color.primary.opacity(0.11) : .clear,
                                        in: .rect(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(documentSectionTitle(item))
                    .accessibilityAddTraits(current == item ? .isSelected : [])
                    .help(documentSectionTitle(item))
                }
            }
            .padding(2)
            .background(.quaternary, in: .rect(cornerRadius: 6))
            HStack {
                Text(documentSectionTitle(current)).font(.headline)
                Spacer()
                documentSidebarActions?(current)
            }
            .frame(minHeight: 27)
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func documentSectionTitle(_ section: ReaderSidebarSection) -> String {
        switch section {
        case .contents: String(appLocalized: "Outline")
        case .pages: String(appLocalized: "Thumbnails")
        default: section.title
        }
    }

    private func documentSectionIcon(_ section: ReaderSidebarSection, selected: Bool) -> String {
        switch section {
        case .bookmarks: selected ? "bookmark.fill" : "bookmark"
        case .contents: "list.bullet"
        case .annotations: selected ? "a.square.fill" : "a.square"
        case .pages: selected ? "doc.fill" : "doc"
        default: section.icon
        }
    }

    private func sidebarHeader(_ current: ReaderSidebarSection, compact: Bool, showsSections: Bool,
                               close: @escaping () -> Void) -> some View {
            HStack {
                if compact && showsSections {
                    Menu {
                        ForEach(sections) { item in
                            Button { section = item } label: {
                                Label(item.title, systemImage: item.icon)
                            }
                        }
                    } label: {
                        Label(current.title, systemImage: current.icon)
                    }
                    .accessibilityLabel("Reader Sections")
                } else {
                    Label(current.title, systemImage: current.icon).font(.headline)
                }
                Spacer()
                if showsPanelNavigation(current) && (!usesGroupedDocumentToolbar || placesDocumentToolbarAboveColumns) {
                    Button("Close Reader Sidebar", systemImage: "xmark", action: close)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
            }
            .padding([.horizontal, .top], 12)
    }

    private func clamped(_ proposed: CGFloat) -> CGFloat {
        let maximum = usesLandscapeAIWidth ? width / 2 : min(470, max(0, (width - resizeHandleOutset) * 0.5))
        return min(max(min(248, maximum), proposed), maximum)
    }
}

#if os(macOS)
struct ReaderSidebarResizeInput: NSViewRepresentable {
    static let hitWidth: CGFloat = 20

    let directions: NSHorizontalDirection.Set
    var lineAtLeadingEdge = false
    let update: (CGFloat) -> Void
    let finish: (CGFloat?) -> Void

    static func directions(at width: CGFloat, growsToRight: Bool, clamp: (CGFloat) -> CGFloat) -> NSHorizontalDirection.Set {
        let canGrow = clamp(width + 1) > width
        let canShrink = clamp(width - 1) < width
        guard canGrow != canShrink else { return .all }
        return canGrow == growsToRight ? .right : .left
    }

    func makeNSView(context: Context) -> Handle {
        let handle = Handle()
        handle.clipsToBounds = true
        return handle
    }

    func updateNSView(_ view: Handle, context: Context) { view.updateInput(self) }

    static func dismantleNSView(_ view: Handle, coordinator: ()) { view.detach() }

    final class Handle: NSView {
        private static let attachedHandles = NSHashTable<Handle>.weakObjects()
        private var input: ReaderSidebarResizeInput?
        private var origin: CGFloat?
        private var cursorTracking: NSTrackingArea?
        private var resizeCursor = NSCursor.columnResize
        private var highlightsLine = false
        private var hitRect: CGRect { bounds.intersection(visibleRect) }

        static func claimCursor(at pointInWindow: CGPoint, in window: NSWindow) -> Bool {
            guard window.isKeyWindow, let handle = attachedHandles.allObjects.first(where: {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor
                    && $0.hitRect.contains($0.convert(pointInWindow, from: nil))
            }) else { return false }
            handle.showResizeIndicator()
            return true
        }

        func updateInput(_ input: ReaderSidebarResizeInput) {
            let changed = self.input?.directions != input.directions
            self.input = input
            guard changed else { return }
            let previousCursor = resizeCursor
            resizeCursor = .columnResize(directions: input.directions)
            refreshCursor(previous: previousCursor)
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            if !hitRect.isEmpty { addCursorRect(hitRect, cursor: resizeCursor) }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if window !== newWindow { detach() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Self.attachedHandles.add(self)
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged(_:)), name: name, object: window)
            }
            refreshCursor()
        }

        @objc private func windowFocusChanged(_ notification: Notification) {
            if notification.name == NSWindow.didBecomeKeyNotification { refreshCursor() }
            else {
                cancelDrag()
                releaseCursor()
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            // AppKit keeps an inVisibleRect area aligned with the grip as the sidebar moves.
            guard cursorTracking == nil else { return }
            let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .cursorUpdate,
                                                            .mouseEnteredAndExited, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            cursorTracking = area
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard highlightsLine else { return }
            let lineWidth: CGFloat = 1
            let x = input?.lineAtLeadingEdge == true ? bounds.minX : bounds.midX - lineWidth / 2
            NSColor.white.withAlphaComponent(0.24).setFill()
            NSBezierPath.fill(NSRect(x: x, y: bounds.minY, width: lineWidth, height: bounds.height))
        }

        override func cursorUpdate(with event: NSEvent) { updateHover(at: event.locationInWindow) }

        override func mouseEntered(with event: NSEvent) { updateHover(at: event.locationInWindow) }

        override func mouseMoved(with event: NSEvent) { updateHover(at: event.locationInWindow) }

        override func mouseExited(with event: NSEvent) {
            if origin == nil, !hitRect.contains(convert(event.locationInWindow, from: nil)) { releaseCursor() }
        }

        override func mouseDown(with event: NSEvent) {
            origin = event.locationInWindow.x
            showResizeIndicator()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let origin else { return }
            showResizeIndicator()
            input?.update(event.locationInWindow.x - origin)
        }

        override func mouseUp(with event: NSEvent) {
            guard let origin else { return }
            self.origin = nil
            input?.finish(event.locationInWindow.x - origin)
            refreshCursor()
        }

        func detach() {
            Self.attachedHandles.remove(self)
            NotificationCenter.default.removeObserver(self)
            cancelDrag()
            releaseCursor()
        }

        private func cancelDrag() {
            guard origin != nil else { return }
            origin = nil
            let finish = input?.finish
            Task { @MainActor in finish?(nil) }
        }

        private func refreshCursor(previous: NSCursor? = nil) {
            guard let window, window.isKeyWindow else { return }
            window.invalidateCursorRects(for: self)
            updateHover(at: window.mouseLocationOutsideOfEventStream, previous: previous)
        }

        private func updateHover(at pointInWindow: CGPoint, previous: NSCursor? = nil) {
            if origin != nil || hitRect.contains(convert(pointInWindow, from: nil)) { showResizeIndicator() }
            else { releaseCursor(previous: previous) }
        }

        private func showResizeIndicator() {
            guard window?.isKeyWindow == true, !isHiddenOrHasHiddenAncestor else { return }
            resizeCursor.set()
            setLineHighlighted(true)
        }

        private func releaseCursor(previous: NSCursor? = nil) {
            setLineHighlighted(false)
            if NSCursor.current === resizeCursor || NSCursor.current === previous { NSCursor.arrow.set() }
        }

        private func setLineHighlighted(_ highlighted: Bool) {
            guard highlightsLine != highlighted else { return }
            highlightsLine = highlighted
            needsDisplay = true
        }
    }
}

struct ReaderChatSidebarWidth: DynamicProperty {
    @AppStorage private var preferredWidth: Double
    private let ai: Bool

    init(ai: Bool = false) {
        self.ai = ai
        // The inspector and PDF tool properties previously shared this preference with AI.
        _preferredWidth = AppStorage(wrappedValue: ai ? 0.0 : 350.0,
                                     ai ? "readerAISidebarWidth" : "readerChatSidebarWidth")
    }

    @State private var adjustment: CGFloat = 0

    private func clamped(_ proposed: CGFloat, in availableWidth: CGFloat) -> CGFloat {
        let limit = ai ? max(750, availableWidth / 2) : 750
        let maximum = min(limit, max(0, availableWidth * 0.65))
        return min(max(min(245, maximum), proposed), maximum)
    }

    private func baseWidth(in availableWidth: CGFloat) -> CGFloat {
        clamped(ai && preferredWidth == 0 ? availableWidth / 2 : preferredWidth, in: availableWidth)
    }

    func width(in availableWidth: CGFloat) -> CGFloat {
        clamped(baseWidth(in: availableWidth) + adjustment, in: availableWidth)
    }

    @MainActor func column<Content: View>(in availableWidth: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: width(in: availableWidth))
            .frame(maxHeight: .infinity, alignment: .top)
            .background(.background)
            .overlay(alignment: .leading) { handle(in: availableWidth) }
    }

    @MainActor private func handle(in availableWidth: CGFloat) -> some View {
        let directions = ReaderSidebarResizeInput.directions(at: width(in: availableWidth), growsToRight: false) {
            clamped($0, in: availableWidth)
        }
        return Rectangle().fill(.quaternary)
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .frame(width: ReaderSidebarResizeInput.hitWidth, alignment: .leading)
            .contentShape(.rect)
            .overlay {
                ReaderSidebarResizeInput(directions: directions, lineAtLeadingEdge: true,
                    update: { adjustment = -$0 }, finish: { translation in
                        adjustment = 0
                        if let translation {
                            preferredWidth = clamped(baseWidth(in: availableWidth) - translation, in: availableWidth)
                        }
                    })
            }
            .accessibilityLabel("Reader Sidebar Width")
            .accessibilityValue("\(Int(width(in: availableWidth)))")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: preferredWidth = clamped(baseWidth(in: availableWidth) + 24, in: availableWidth)
                case .decrement: preferredWidth = clamped(baseWidth(in: availableWidth) - 24, in: availableWidth)
                @unknown default: break
                }
            }
    }
}

struct ReaderPublicationToolbarGroup: ViewModifier {
    @Environment(\.readerUsesNativeEbookTitlebar) private var usesNativeEbookTitlebar

    @ViewBuilder
    func body(content: Content) -> some View {
        if usesNativeEbookTitlebar {
            content.fixedSize()
        } else {
            content
                .padding(3)
                .background(.regularMaterial, in: .rect(cornerRadius: 11))
                .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(.primary.opacity(0.14), lineWidth: 0.5) }
                .fixedSize()
        }
    }
}
#endif

#if os(iOS)
private struct ReaderStabilizedTopSafeArea<Content: View>: View {
    @Environment(\.readerControls) private var controls
    let revealControls: Bool
    @ViewBuilder let content: (CGFloat) -> Content
    @State private var statusBarInset: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let top = geometry.safeAreaInsets.top
            // Keep the last visible status bar height when the system reports zero in immersive mode.
            let inset = top > 0 ? top : statusBarInset ?? 32
            content(inset)
                .overlayPreferenceValue(ReaderPageBookmarkHitRegions.self) { bookmarks in
                    if revealControls, UIDevice.current.userInterfaceIdiom == .pad,
                       let controls, controls.hidden {
                        // Cover the hidden toolbar without turning a page or moving the cursor.
                        GeometryReader { header in
                            let bounds = CGRect(origin: .zero, size: header.size)
                            let area = Path { path in
                                path.addRect(bounds)
                                for bookmark in bookmarks {
                                    let overlap = bounds.intersection(header[bookmark])
                                    if !overlap.isEmpty { path.addRect(overlap) }
                                }
                            }
                            Color.clear
                                .contentShape(area, eoFill: true)
                                .onTapGesture { controls.show() }
                                .accessibilityHidden(true)
                        }
                        .frame(height: inset + ReaderPresentation.toolbarHeight)
                        .frame(maxHeight: .infinity, alignment: .top)
                    }
                }
                .ignoresSafeArea(.container, edges: .top)
                .onChange(of: top, initial: true) { _, inset in
                    if inset > 0 { statusBarInset = inset }
                }
        }
    }
}

#endif

private struct ReaderPublicationPanel<Content: View>: View {
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let safeArea = geometry.safeAreaInsets
            let shortEdge = min(size.width + safeArea.leading + safeArea.trailing,
                                size.height + safeArea.top + safeArea.bottom)
            let width = min(928, shortEdge - 40, size.width - 32)
            ZStack {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .onTapGesture(perform: close)
                    .accessibilityHidden(true)
                content()
                    .frame(width: max(1, width), height: max(1, size.height - 24))
                    .background(.background)
                    .clipShape(.rect(cornerRadius: 24))
                    .overlay {
                        RoundedRectangle(cornerRadius: 24).strokeBorder(.quaternary)
                            .allowsHitTesting(false)
                    }
                    .shadow(color: .black.opacity(0.18), radius: 24, y: 8)
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
            }
        }
    }
}

private struct ReaderPublicationNavigator<Content: View>: View {
    let title: String
    let position: String?
    let deletion: ReaderPublicationDeletion?
    let sections: [ReaderSidebarSection]
    let current: ReaderSidebarSection
    let select: (ReaderSidebarSection) -> Void
    let close: () -> Void
    var popoverTheme: ReaderWebAppearance.Theme? = nil
    var popoverActions: AnyView? = nil
    @ViewBuilder let content: () -> Content
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var deleting = false
    @State private var deletionError: String?

    var body: some View {
        Group {
            #if os(macOS)
            if let popoverTheme {
                navigationContent
                    .background(Color(cgColor: EBookTypography.background(popoverTheme).systemColor).opacity(0.85))
            } else {
                ReaderPublicationPanel(close: { if !deleting { close() } }) { navigationContent }
            }
            #else
            ReaderPublicationPanel(close: { if !deleting { close() } }) { navigationContent }
            #endif
        }
        .onChange(of: current) { _, _ in endSelection() }
        .onChange(of: deletion?.ids) { _, ids in
            guard let ids, !ids.isEmpty else { endSelection(); return }
            selection.formIntersection(ids)
        }
        .alert("Could Not Delete Items", isPresented: Binding(get: { deletionError != nil },
                                                             set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deletionError ?? "")
        }
    }

    private var navigationContent: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if popoverTheme != nil {
                Text(current.publicationPanelTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 37)
                    .accessibilityAddTraits(.isHeader)
                    .overlay(alignment: .trailing) {
                        HStack(spacing: 5) {
                            if let popoverActions { popoverActions }
                            if let deletion, !deletion.ids.isEmpty { selectionButton(isEmpty: false) }
                        }
                        .padding(.trailing, 10)
                    }
            } else {
                navigatorHeader
            }
            #else
            navigatorHeader
            #endif
            Divider().padding(.horizontal, popoverTheme == nil ? 0 : 12)
            content()
                .environment(\.readerPublicationSelection, selecting && deletion != nil ? $selection : nil)
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if os(iOS)
                .padding(.horizontal, 16)
                #endif
            if selecting, deletion != nil { selectionFooter }
        }
        .disabled(deleting)
        .accessibilityIdentifier("ReaderPublicationNavigator")
    }

    private var navigatorHeader: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                positionLabel
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 44)
            .overlay(alignment: .topLeading) {
                Button("Close", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .keyboardShortcut(.cancelAction)
            }
            .overlay(alignment: .topTrailing) {
                if let deletion {
                    selectionButton(isEmpty: deletion.ids.isEmpty)
                }
            }
            .padding(20)
            HStack(spacing: 8) {
                ForEach(sections) { item in
                    Button { select(item) } label: {
                        VStack(spacing: 8) {
                            Label(item == .annotations ? String(appLocalized: "Highlights") : item.title,
                                  systemImage: item.icon)
                                .lineLimit(1)
                                .font(.subheadline.weight(item == current ? .semibold : .regular))
                                .frame(maxWidth: .infinity, minHeight: 30)
                            Rectangle()
                                .fill(item == current ? Color.accentColor : .clear)
                                .frame(height: 2)
                        }
                        .contentShape(Rectangle())
                        .foregroundStyle(item == current ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == current ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func selectionButton(isEmpty: Bool) -> some View {
        let title: LocalizedStringKey = selecting ? "Done" : "Select Items"
        return Button(title, systemImage: selecting ? "checkmark" : "checklist") {
            if selecting { endSelection() }
            else { selecting = true }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
        .disabled(isEmpty && !selecting)
        .accessibilityIdentifier("ReaderPublicationSelectionMode")
    }

    private var selectionFooter: some View {
        VStack(spacing: 0) {
            Divider()
            Text("\(selection.count) selected")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 52)
                .padding(.horizontal, 56)
                .overlay(alignment: .trailing) {
                    Button("Delete Selected Items", systemImage: "trash", role: .destructive, action: deleteSelection)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.circle)
                        .disabled(selection.isEmpty)
                        .padding(.trailing, 16)
                }
        }
    }

    private func endSelection() {
        selecting = false
        selection.removeAll()
    }

    private func deleteSelection() {
        guard !deleting, let deletion else { return }
        let ids = selection.intersection(deletion.ids)
        guard !ids.isEmpty else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await deletion.remove(ids)
                selection.subtract(ids)
            } catch {
                deletionError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var positionLabel: some View {
        if let position {
            Text(position).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

private struct ReaderSpreadTitlebarLayout: Layout {
    private let spacing: CGFloat = 12
    var fitsNarrowWindows = false
    var pinsTitles = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let navigation = subviews[0].sizeThatFits(.unspecified).width
        let tools = subviews[subviews.count - 1].sizeThatFits(.unspecified).width
        let titleWidth: CGFloat = fitsNarrowWindows ? 8 : 72
        let minimum = 2 * (max(navigation, tools) + spacing + titleWidth)
        return CGSize(width: max(proposal.width ?? 0, minimum), height: 44)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let navigationWidth = subviews[0].sizeThatFits(.unspecified).width
        let tools = subviews[subviews.count - 1]
        let toolsWidth = tools.sizeThatFits(.unspecified).width
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        tools.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        if subviews.count == 3 {
            let inset = max(navigationWidth, toolsWidth) + spacing
            placeTitle(subviews[1], near: bounds.midX, y: bounds.midY,
                       between: bounds.minX + inset, and: bounds.maxX - inset)
            return
        }
        placeTitle(subviews[1], near: bounds.minX + bounds.width / 4, y: bounds.midY,
                   between: bounds.minX + navigationWidth + spacing, and: bounds.midX - spacing / 2)
        placeTitle(subviews[2], near: bounds.maxX - bounds.width / 4, y: bounds.midY,
                   between: bounds.midX + spacing / 2, and: bounds.maxX - toolsWidth - spacing)
    }

    private func placeTitle(_ title: LayoutSubview, near center: CGFloat, y: CGFloat,
                            between left: CGFloat, and right: CGFloat) {
        let width = min(title.sizeThatFits(.unspecified).width, max(0, right - left))
        // Keep the center independent of the current title or remaining page count.
        let x = pinsTitles ? (left + right - width) / 2 : min(max(center - width / 2, left), right - width)
        title.place(at: CGPoint(x: x, y: y), anchor: .leading, proposal: ProposedViewSize(width: width, height: 44))
    }
}

@MainActor
struct ReaderBookmarkPanel {
    let list: ReaderBookmarkList
    var bookmarks: [ReaderBookmark] { list.items }
    var select: ((ReaderBookmark) -> Void)?
    var remove: ((ReaderBookmark) -> Void)?
    var removeMultiple: (@MainActor (Set<String>) async throws -> Void)?
    var editingBookmark: Binding<String?>?
    var selectedBookmark: Binding<String?>?
    var rename: ((String, String) -> Void)?

    @ViewBuilder
    func content(afterSelection: @escaping () -> Void = {}, interactive: Bool = true,
                 editsOnClick: Bool = false,
                 pageOrder: [String: Int]? = nil,
                 publicationDetails: ((ReaderLocation) -> (chapter: String?, page: Int?))? = nil) -> some View {
        if bookmarks.isEmpty {
            ContentUnavailableView("No Bookmarks", systemImage: "bookmark")
        } else {
            ScrollViewReader { proxy in
                List(bookmarks.sorted { lhs, rhs in
                    if let pageOrder {
                        let left = ReaderPDFAnchor.pageID(for: lhs.location).flatMap { pageOrder[$0] } ?? Int.max
                        let right = ReaderPDFAnchor.pageID(for: rhs.location).flatMap { pageOrder[$0] } ?? Int.max
                        if left != right { return left < right }
                    }
                    if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                    return lhs.id < rhs.id
                }) { bookmark in
                    Group {
                        if interactive, let editingBookmark, editingBookmark.wrappedValue == bookmark.id, let rename {
                            ReaderSidebarTitleEditor(title: displayTitle(bookmark, chapter: publicationDetails?(bookmark.location).chapter),
                                                      isSelected: selectedBookmark?.wrappedValue == bookmark.id,
                                                      save: { rename(bookmark.id, $0) }, close: {
                                if editingBookmark.wrappedValue == bookmark.id { editingBookmark.wrappedValue = nil }
                            })
                        } else {
                            row(bookmark, afterSelection: afterSelection, interactive: interactive, editsOnClick: editsOnClick,
                                publicationDetails: publicationDetails)
                        }
                    }
                    .id(bookmark.id)
                    .listRowBackground(editsOnClick && selectedBookmark?.wrappedValue == bookmark.id
                                       ? Color.accentColor.opacity(0.19) : nil)
                }
                .onChange(of: editingBookmark?.wrappedValue, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    @ViewBuilder
    private func row(_ bookmark: ReaderBookmark, afterSelection: @escaping () -> Void, interactive: Bool,
                     editsOnClick: Bool,
                     publicationDetails: ((ReaderLocation) -> (chapter: String?, page: Int?))?) -> some View {
        if interactive, let select {
            ReaderPublicationSelectableRow(id: bookmark.id, action: {
                if editsOnClick, let editingBookmark, let selectedBookmark, rename != nil {
                    if selectedBookmark.wrappedValue == bookmark.id {
                        editingBookmark.wrappedValue = bookmark.id
                    } else {
                        selectedBookmark.wrappedValue = bookmark.id
                        select(bookmark)
                        afterSelection()
                    }
                } else {
                    select(bookmark)
                    afterSelection()
                }
            }) {
                label(bookmark, publicationDetails: publicationDetails)
            } menu: {
                if editsOnClick {
                    Button("Go to Bookmark") { select(bookmark); afterSelection() }
                }
                if let editingBookmark, rename != nil {
                    Button("Rename Bookmark") {
                        selectedBookmark?.wrappedValue = bookmark.id
                        editingBookmark.wrappedValue = bookmark.id
                    }
                }
                if let remove {
                    Button("Remove Bookmark", role: .destructive) { remove(bookmark) }
                }
            }
            .accessibilityAddTraits(editsOnClick && selectedBookmark?.wrappedValue == bookmark.id ? .isSelected : [])
        } else {
            label(bookmark, publicationDetails: publicationDetails)
        }
    }

    @ViewBuilder
    private func label(_ bookmark: ReaderBookmark,
                       publicationDetails: ((ReaderLocation) -> (chapter: String?, page: Int?))?) -> some View {
        if let details = publicationDetails?(bookmark.location) {
            ReaderPublicationRow(page: details.page, date: bookmark.createdAt) {
                ReaderBookmarkTitle(text: displayTitle(bookmark, chapter: details.chapter))
            }
        } else {
            Text(bookmark.title)
        }
    }

    private func displayTitle(_ bookmark: ReaderBookmark, chapter: String?) -> String {
        bookmark.hasCustomTitle == true ? bookmark.title : chapter ?? bookmark.title
    }
}

private struct ReaderBookmarkTitle: View {
    let text: String
    @Environment(\.readerPublicationPopover) private var isPopover

    var body: some View {
        Text(text).fontWeight(isPopover ? .semibold : nil)
    }
}

struct ReaderPageBookmarkButton: View {
    #if os(macOS)
    static let size = CGSize(width: 29, height: 30)
    #else
    static let size = CGSize(width: 44, height: 44)
    #endif

    let ids: Set<String>
    let enabled: Bool
    let remove: (Set<String>) -> Void
    let add: () -> Void
    private var marked: Bool { !ids.isEmpty }

    private func toggle() {
        if marked { remove(ids) } else { add() }
    }

    #if os(macOS)
    @State private var hovering = false
    #endif

    var body: some View {
        Button(action: toggle) {
            Image(systemName: marked ? "bookmark.fill" : "bookmark")
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(marked ? Color.red : Color.blue)
                #if os(macOS)
                .opacity(marked || hovering ? 1 : 0)
                #endif
                .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering = $0 }
        #endif
        .accessibilityLabel(marked ? "Remove Page Bookmark" : "Add Page Bookmark")
        .disabled(!enabled)
        #if os(iOS)
        .anchorPreference(key: ReaderPageBookmarkHitRegions.self, value: .bounds) { [$0] }
        #endif
    }
}

/// Let the label and row whitespace toggle the same binding as the native chevron.
/// Keep the action on the label so taps on children never toggle their parent.
struct ReaderSidebarDisclosureLabel: View {
    let title: LocalizedStringKey
    var icon: String? = nil
    @Binding var isExpanded: Bool
    var isSectionHeader = false

    var body: some View {
        Button {
            withAnimation { isExpanded.toggle() }
        } label: {
            Group {
                if let icon {
                    Label(title, systemImage: icon)
                } else {
                    Text(title)
                }
            }
            .frame(maxWidth: .infinity, minHeight: isSectionHeader ? nil : 32, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // Include the list's vertical insets in the button without growing the row.
        .padding(.vertical, isSectionHeader ? 0 : -4)
    }
}

struct ReaderSidebarCreationField: View {
    let prompt: LocalizedStringKey
    let identifier: String
    let save: @MainActor (String) async throws -> Void
    let cancel: () -> Void
    @State private var name = ""
    @State private var saving = false
    @State private var issue: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(prompt, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier(identifier)
                    .focused($focused)
                    .onSubmit(commit)
                Button("Save", systemImage: "checkmark", action: commit)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", systemImage: "xmark", action: cancel)
            }
            .buttonStyle(.borderless)
            .labelStyle(.iconOnly)
            .disabled(saving)
            if let issue { Text(verbatim: issue).font(.caption).foregroundStyle(.secondary) }
        }
        .task {
            await Task.yield()
            if !Task.isCancelled { focused = true }
        }
        #if os(macOS)
        .onExitCommand { if !saving { cancel() } }
        #endif
    }

    private func commit() {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !saving else { return }
        saving = true
        issue = nil
        Task {
            defer { saving = false }
            do { try await save(title) }
            catch { issue = error.localizedDescription }
        }
    }
}

struct ReaderSidebarTitleEditor: View {
    let prompt: LocalizedStringKey
    let identifier: String
    @State private var title: String
    private let originalTitle: String?
    @State private var finished = false
    @FocusState private var focused: Bool
    let isSelected: Bool
    let save: (String) -> Void
    let close: () -> Void

    init(title: String, isSelected: Bool, isNew: Bool = false, prompt: LocalizedStringKey = "Bookmark Name",
         identifier: String = "ReaderBookmarkName", save: @escaping (String) -> Void, close: @escaping () -> Void) {
        self.prompt = prompt
        self.identifier = identifier
        _title = State(initialValue: title)
        originalTitle = isNew ? nil : title
        self.isSelected = isSelected
        self.save = save
        self.close = close
    }

    var body: some View {
        TextField(prompt, text: $title)
            .textFieldStyle(.roundedBorder)
            .focused($focused)
            .accessibilityIdentifier(identifier)
            .task {
                // Let the list finish inserting the row before requesting its field editor.
                await Task.yield()
                if !Task.isCancelled { focused = true }
            }
            .onSubmit(commit)
            .onChange(of: focused) { wasFocused, isFocused in
                if wasFocused && !isFocused { commit() }
            }
            .onChange(of: isSelected) { _, selected in
                if !selected { commit() }
            }
            .onDisappear(perform: commit)
            #if os(macOS)
            .onExitCommand { finish(saving: false) }
            #endif
    }

    private func commit() { finish(saving: true) }

    private func finish(saving: Bool) {
        guard !finished else { return }
        finished = true
        close()
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if saving, !name.isEmpty, name != originalTitle { save(name) }
    }
}

struct ReaderPublicationSelectableRow<Label: View, Menu: View>: View {
    let id: String
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @ViewBuilder let menu: () -> Menu
    @Environment(\.readerPublicationSelection) private var selection

    var body: some View {
        if let selection {
            let selected = selection.wrappedValue.contains(id)
            Button {
                if selected { selection.wrappedValue.remove(id) }
                else { selection.wrappedValue.insert(id) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    label()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            Button(action: action, label: label)
                .contextMenu { menu() }
        }
    }
}

struct ReaderPublicationRow<Label: View>: View {
    var page: Int? = nil
    var date: Date? = nil
    @ViewBuilder let label: () -> Label
    @Environment(\.readerPublicationPopover) private var isPopover

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                label()
                if let date {
                    Group {
                        if Calendar.current.isDateInToday(date) { Text("Today") }
                        else if isPopover, Calendar.current.isDateInYesterday(date) { Text("Yesterday") }
                        else if isPopover { Text(date, format: .dateTime.weekday(.wide).month(.wide).day().year()) }
                        else { Text(date, format: .dateTime.year().month(.abbreviated).day()) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let page {
                Text(page, format: .number)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Page \(page)"))
            }
        }
        .padding(.vertical, isPopover ? 7 : 5)
        .contentShape(Rectangle())
    }
}

struct ReaderBookMarkLabel: View {
    let mark: ReaderTextMark
    var showsColor = false
    @Environment(\.readerPublicationPopover) private var isPopover

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(mark.location.quote ?? String(appLocalized: "Highlighted Text"))
                .font(isPopover ? .system(.body, design: .serif) : nil)
                .underline(showsColor && mark.style == .underline, color: Color(cgColor: ReaderTextMark.underlineInk))
                .lineLimit(3)
                .background(showsColor && mark.style != .underline ? Color(cgColor: mark.color.epubColor(alpha: 0.30).systemColor) : .clear)
            if !mark.note.isEmpty {
                Text(mark.note).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
    }
}

struct ReaderBookHighlightsPreview: View {
    let marks: [ReaderTextMark]

    var body: some View {
        if marks.isEmpty {
            ContentUnavailableView("No Highlights or Notes", systemImage: "highlighter")
        } else {
            List(marks.sorted { $0.createdAt > $1.createdAt }) { mark in
                ReaderBookMarkLabel(mark: mark)
            }
        }
    }
}
