import SwiftUI

extension EnvironmentValues {
    @Entry var readerTabIsActive = true
    @Entry var readerTabBar: ReaderTabBar? = nil
    @Entry var readerNavigationToggle: ReaderNavigationToggle? = nil
    @Entry var readerBookToolbar: ReaderBookToolbar? = nil
    @Entry var readerPDFRevisionWrites: ReaderPDFRevisionWrites? = nil
}

#if os(macOS)
extension EnvironmentValues {
    @Entry var readerTabBarHeight: CGFloat = 0
}
#endif

struct ReaderBookmarkFeedback: Equatable {
    enum Change { case added, removed }

    let change: Change
    let shownAt = ContinuousClock.now

    var title: String {
        switch change {
        case .added: String(localized: "Bookmark: Added")
        case .removed: String(localized: "Bookmark: Removed")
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
            #if os(iOS)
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
            #else
            standardBookmarkButton
            #endif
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

#if os(iOS)
struct ReaderLibraryBackButton: View {
    var dark = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ReaderRoundButtonLabel(symbol: "chevron.backward", dark: dark)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
        .accessibilityIdentifier("ReaderPublicationBack")
    }
}
#endif

struct ReaderImmersiveBookmark: View {
    var body: some View {
        Image(systemName: "bookmark.fill")
            .foregroundStyle(.red)
            .frame(width: 28, height: 28)
            .background(.primary.opacity(0.10), in: .circle)
            .accessibilityLabel("Bookmark")
            .accessibilityAddTraits(.isSelected)
            .accessibilityIdentifier("ReaderImmersiveBookmark")
            .allowsHitTesting(false)
    }
}

struct ReaderTabBar: View {
    let tabs: ReaderTabs
    let select: (ReaderTabs.Selection) -> Void
    let close: (String) -> Void
    var showsLibraryTab = true

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    if showsLibraryTab {
                        tab(.library, title: String(localized: "Library"), icon: "books.vertical")
                            .id(ReaderTabs.Selection.library)
                    }
                    ForEach(tabs.books) { book in
                        tab(.book(book.id), title: book.title, icon: nil)
                            .id(ReaderTabs.Selection.book(book.id))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)
            .onChange(of: tabs.selection, initial: true) { _, selection in
                scroll.scrollTo(selection, anchor: .center)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityLabel("Reading Tabs")
    }

    var navigationMenu: some View {
        Menu("Open Books", systemImage: "books.vertical") {
            Button("Library", systemImage: "books.vertical") { select(.library) }
            Divider()
            ForEach(tabs.books) { book in
                Button { select(.book(book.id)) } label: {
                    if tabs.selection == .book(book.id) {
                        Label(book.title, systemImage: "checkmark")
                    } else {
                        Text(book.title)
                    }
                }
            }
            if case .book(let id) = tabs.selection {
                Divider()
                Button("Close Tab", systemImage: "xmark") { close(id) }
            }
        }
    }

    private func tab(_ selection: ReaderTabs.Selection, title: String, icon: String?) -> some View {
        let selected = tabs.selection == selection
        return HStack(spacing: 2) {
            Button { select(selection) } label: {
                HStack(spacing: 6) {
                    if let icon { Image(systemName: icon) }
                    Text(title).lineLimit(1).truncationMode(.middle)
                }
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 8)
                .frame(minHeight: 30)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(title)

            if case .book(let id) = selection {
                Button { close(id) } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.medium))
                        .frame(width: 28, height: 30)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Close \(title)")
                .help("Close Tab")
            }
        }
        .frame(maxWidth: 220)
        .background(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(0.05), in: .rect(cornerRadius: 6))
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
