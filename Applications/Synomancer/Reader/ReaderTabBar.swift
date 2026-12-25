import SwiftUI
#if os(iOS)
import UIKit
#endif

enum ReaderPresentation {
    static let editingToolsHeight: CGFloat = 40
    #if os(macOS)
    static let toolbarHeight = editingToolsHeight
    #else
    static let toolbarHeight: CGFloat = 54
    #endif

    @MainActor static var usesFullReader: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #elseif os(macOS)
        true
        #else
        false
        #endif
    }
}

extension EnvironmentValues {
    @Entry var readerTabIsActive = true
    @Entry var readerTabBar: ReaderTabBar? = nil
    @Entry var readerNavigationToggle: ReaderNavigationToggle? = nil
    @Entry var readerBookToolbar: ReaderBookToolbar? = nil
    @Entry var readerPDFRevisionWrites: ReaderPDFRevisionWrites? = nil
}

struct ReaderBookmarkFeedback: Equatable {
    enum Change { case added, removed }

    let change: Change
    let shownAt = ContinuousClock.now

    var title: String {
        switch change {
        case .added: String(appLocalized: "Bookmark: Added")
        case .removed: String(appLocalized: "Bookmark: Removed")
        }
    }
}

struct ReaderBookToolbar: View {
    let continueLatest: (() -> Void)?
    let continueOther: (() -> Void)?
    let canBookmark: Bool
    var addBookmark: () -> Void
    let removeBookmarks: (Set<String>) -> Void
    let switchEdition: (() -> Void)?
    let switchingEdition: Bool
    var bookmarkIDs: Set<String> = []
    var bookmarkFeedback: ReaderBookmarkFeedback?

    var isBookmarked: Bool { !bookmarkIDs.isEmpty }
    var bookmarkIcon: String { isBookmarked ? "bookmark.fill" : "bookmark" }
    var bookmarkTitle: LocalizedStringKey { isBookmarked ? "Remove Bookmark" : "Add Bookmark" }

    var body: some View {
        otherActions
        bookmarkButton()
    }

    @ViewBuilder
    var otherActions: some View {
        if switchingEdition {
            ProgressView().controlSize(.small).accessibilityLabel("Opening Reading Edition")
        } else if let switchEdition {
            Button("Switch Reading Edition", systemImage: "books.vertical", action: switchEdition)
        }
        if let continueLatest, let continueOther {
            Menu("Continue Reading", systemImage: "rectangle.on.rectangle") {
                Button("Continue from Latest Position", action: continueLatest)
                Button("Continue from Other Device", action: continueOther)
            }
        } else if let resume = continueOther ?? continueLatest {
            Button("Continue from Other Device", systemImage: "rectangle.on.rectangle", action: resume)
        }
    }

    func bookmarkButton(round: Bool = false, dark: Bool = false, immersive: Bool = false) -> some View {
        Group {
            if round {
                Button(action: toggleBookmark) {
                    ReaderRoundButtonLabel(symbol: bookmarkIcon, dark: dark && !isBookmarked,
                                           ink: isBookmarked ? .red : nil)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(bookmarkTitle))
            } else {
                standardBookmarkButton
            }
        }
        .accessibilityAddTraits(isBookmarked ? .isSelected : [])
        .accessibilityIdentifier(immersive ? "ReaderImmersiveBookmark" : "ReaderAddBookmark")
        .disabled(!canBookmark)
    }

    private var standardBookmarkButton: some View {
        Button(bookmarkTitle, systemImage: bookmarkIcon, action: toggleBookmark)
            .foregroundStyle(isBookmarked ? AnyShapeStyle(Color.red) : AnyShapeStyle(.foreground))
    }

    func toggleBookmark() {
        guard canBookmark else { return }
        if isBookmarked { removeBookmarks(bookmarkIDs) }
        else { addBookmark() }
    }
}

struct ReaderPublicationExitButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let tabBar: ReaderTabBar
    var followsTheme = false

    var body: some View {
        let close = tabBar.closePublication
        Button {
            if let close {
                close()
            } else {
                tabBar.select(.library)
            }
        } label: {
            ReaderRoundButtonLabel(symbol: close == nil ? "chevron.backward" : "xmark",
                                   dark: followsTheme && colorScheme == .dark)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(close == nil ? "Back" : "Close"))
        .accessibilityIdentifier(close == nil ? "ReaderPublicationBack" : "ReaderPublicationClose")
    }
}

struct ReaderTabBar: View {
    static let height: CGFloat = 38
    let tabs: ReaderTabs
    let select: (ReaderTabs.Selection) -> Void
    let close: (ReaderTabs.Selection) -> Void
    var showsLibraryTab = true
    var standalone = false
    var usesWindowTitlebar = false
    var usesCompactWindowTitlebar = false
    var comparisonTitle: ((String) -> String?)? = nil
    var closeComparison: ((String) -> Void)? = nil
    var openNewTab: (() -> Void)?
    var closePublication: (() -> Void)?

    var body: some View {
        Group {
            if standalone {
                EmptyView()
            } else if usesWindowTitlebar {
                Group {
                    if usesCompactWindowTitlebar {
                        // Keep the native toolbar item small enough for AppKit to leave it visible.
                        HStack(spacing: 6) {
                            titlebarNavigationMenu
                            newTabButton
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityElement(children: .contain)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                tabsRow.fixedSize(horizontal: true, vertical: false)
                                newTabButton
                            }
                            HStack(spacing: 6) {
                                scrollingTabs
                                titlebarNavigationMenu
                                newTabButton
                            }
                        }
                    }
                }
                #if os(macOS)
                .readerTitlebarControls()
                #endif
                .frame(maxWidth: usesCompactWindowTitlebar ? nil : .infinity, alignment: .leading)
                .frame(height: 32)
            } else {
                scrollingTabs
                    .frame(height: Self.height)
                    .background(.bar)
                    .overlay(alignment: .bottom) { Divider() }
            }
        }
        .accessibilityLabel("Reading Tabs")
        .accessibilityIdentifier("ReaderReadingTabs")
    }

    private var titlebarNavigationMenu: some View {
        navigationMenu
            .labelStyle(.iconOnly)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityIdentifier("ReaderOpenTabs")
            .help("Open Tabs")
    }

    @ViewBuilder
    private var newTabButton: some View {
        if let openNewTab {
            Button(action: openNewTab) {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 30, height: 30)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Tab")
            .accessibilityIdentifier("ReaderNewTab")
            .help("New Tab")
        }
    }

    private var visibleTabs: [ReaderTabs.Selection] {
        usesWindowTitlebar ? tabs.order : tabs.books.map { .book($0.id) }
    }

    private func title(for tab: ReaderTabs.Selection) -> String {
        switch tab {
        case .library: String(appLocalized: "Library")
        case .book(let id): tabs.books.first(where: { $0.id == id })?.title ?? ""
        case .newTab: String(appLocalized: "New Tab")
        case .note(let id): tabs.noteTitles[id] ?? ""
        }
    }

    private var scrollingTabs: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                tabsRow
            }
            .scrollIndicators(.hidden)
            .onChange(of: tabs.selection, initial: true) { _, selection in
                scroll.scrollTo(selection, anchor: .center)
            }
        }
    }

    private var tabsRow: some View {
        HStack(spacing: 4) {
            if showsLibraryTab {
                tab(.library, title: String(appLocalized: "Library"), icon: "books.vertical")
                    .id(ReaderTabs.Selection.library)
            }
            ForEach(visibleTabs, id: \.self) { item in
                if usesWindowTitlebar, case .book(let id) = item,
                   let book = tabs.books.first(where: { $0.id == id }), book.comparison != .none {
                    comparisonTab(book)
                        .id(item)
                } else {
                    tab(item, title: title(for: item), icon: nil)
                        .id(item)
                }
            }
        }
        .padding(.horizontal, usesWindowTitlebar ? 2 : 8)
        .padding(.vertical, usesWindowTitlebar ? 1 : 4)
    }

    var navigationMenu: some View {
        Menu(usesWindowTitlebar ? "Open Tabs" : "Open Books", systemImage: "books.vertical") {
            if !usesWindowTitlebar {
                Button("Library", systemImage: "books.vertical") { select(.library) }
                Divider()
            }
            ForEach(visibleTabs, id: \.self) { item in
                Button { select(item) } label: {
                    if tabs.selection == item {
                        Label(title(for: item), systemImage: "checkmark")
                    } else {
                        Text(title(for: item))
                    }
                }
            }
            if visibleTabs.contains(tabs.selection) {
                Divider()
                if case .book(let id) = tabs.selection,
                   tabs.books.contains(where: { $0.id == id && $0.comparison != .none }) {
                    Button("Close Comparison Pane", systemImage: "rectangle.righthalf.inset.filled") {
                        closeComparison?(id)
                    }
                }
                Button("Close Tab", systemImage: "xmark") { close(tabs.selection) }
            }
        }
    }

    private func comparisonTab(_ book: ReaderTabs.Book) -> some View {
        let selection = ReaderTabs.Selection.book(book.id)
        let selected = tabs.selection == selection
        let secondTitle = book.comparisonID.flatMap { comparisonTitle?($0) } ?? String(appLocalized: "Choose PDF")
        return HStack(spacing: 2) {
            tab(selection, title: book.title, icon: nil, showsSelectionOutline: false)
            Image(systemName: "link")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Button { select(selection) } label: {
                Text(secondTitle)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Comparison PDF, \(secondTitle)")
            .help(secondTitle)
            Button { closeComparison?(book.id) } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.medium))
                    .frame(width: 24, height: 28)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Close Comparison Pane")
            .help("Close Comparison Pane")
        }
        .padding(.trailing, 2)
        .frame(maxWidth: 376)
        .overlay { titlebarOutline(selected) }
    }

    @ViewBuilder
    private func titlebarOutline(_ selected: Bool) -> some View {
        if usesWindowTitlebar, selected {
            Capsule()
                .strokeBorder(
                    LinearGradient(colors: [.purple, .orange], startPoint: .leading, endPoint: .trailing),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
    }

    private func tab(_ selection: ReaderTabs.Selection, title: String, icon: String?,
                     showsSelectionOutline: Bool = true) -> some View {
        let selected = tabs.selection == selection
        return HStack(spacing: 2) {
            Button { select(selection) } label: {
                HStack(spacing: 6) {
                    if let icon { Image(systemName: icon) }
                    Text(title).lineLimit(1).truncationMode(.middle)
                }
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .frame(minHeight: usesWindowTitlebar ? 28 : 30)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(title)

            if selection != .library {
                Button { close(selection) } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.medium))
                        .frame(width: usesWindowTitlebar ? 24 : 28, height: usesWindowTitlebar ? 28 : 30)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close \(title)")
                .help("Close Tab")
            }
        }
        .frame(maxWidth: usesWindowTitlebar ? 188 : 220)
        .background {
            if !usesWindowTitlebar {
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(0.05))
            }
        }
        .overlay { titlebarOutline(selected && showsSelectionOutline) }
    }
}

struct ReaderNavigationToggle: View {
    let isVisible: Bool
    let toggle: () -> Void

    var body: some View {
        Button("Reading Navigation", systemImage: "sidebar.leading", action: toggle)
            .help(isVisible ? "Hide Reading Navigation" : "Show Reading Navigation")
            .accessibilityValue(isVisible ? "Shown" : "Hidden")
    }
}

struct ReaderOpenBooksSidebar: View {
    let tabs: ReaderTabs
    let select: (ReaderTabs.Selection) -> Void
    let close: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Button { select(.library) } label: {
                Label("Library", systemImage: "books.vertical")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(14)
            Divider()
            List {
                Section("Open Books") { ReaderOpenBookRows(tabs: tabs, select: select, close: close) }
            }
            .listStyle(.sidebar)
        }
        .background(.background)
        .accessibilityIdentifier("OpenBooksSidebar")
    }
}

struct ReaderOpenBookRows: View {
    let tabs: ReaderTabs
    let select: (ReaderTabs.Selection) -> Void
    let close: (String) -> Void

    var body: some View {
        ForEach(tabs.books) { book in
            let selected = tabs.selection == .book(book.id)
            HStack(spacing: 6) {
                Button { select(.book(book.id)) } label: {
                    Label(book.title, systemImage: book.format == .pdf ? "doc.richtext" : "book.closed")
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                Button { close(book.id) } label: {
                    Image(systemName: "xmark").font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close \(book.title)")
            }
            .listRowBackground(selected ? Color.accentColor.opacity(0.14) : Color.clear)
        }
    }
}
