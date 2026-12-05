import SwiftUI

enum ReaderSidebarSection: String, CaseIterable, Identifiable {
    case contents, bookmarks, annotations, ai, pages, search

    var id: Self { self }

    var title: String {
        switch self {
        case .contents: String(localized: "Contents")
        case .bookmarks: String(localized: "Bookmarks")
        case .annotations: String(localized: "Annotations")
        case .ai: String(localized: "AI")
        case .pages: String(localized: "Pages")
        case .search: String(localized: "Search")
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

struct ReaderSidebarToggle: View {
    @Binding var section: ReaderSidebarSection?
    var defaultSection: ReaderSidebarSection = .contents

    var body: some View {
        Button("Reader Sidebar", systemImage: "sidebar.trailing") {
            section = section == nil ? defaultSection : nil
        }
        .accessibilityValue(section?.title ?? String(localized: "Hidden"))
        .help(section == nil ? "Show Reader Sidebar" : "Hide Reader Sidebar")
    }
}

struct ReaderSearchStatus: View {
    let session: ReaderSearchSession

    var body: some View {
        if session.unitCount > 0 {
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
                Menu {
                    Button("Rebuild Search Index", action: session.rebuild)
                    Button("Clear Search Index", action: session.clearIndex)
                } label: {
                    Label("Search Index", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .help("Search Index")
            }
            .font(.caption)
        }
    }
}

struct ReaderSidebarLayout<Reader: View, Panel: View, Tools: View>: View {
    @Binding var section: ReaderSidebarSection?
    let sections: [ReaderSidebarSection]
    @ViewBuilder let reader: () -> Reader
    @ViewBuilder let panel: (ReaderSidebarSection, @escaping () -> Void) -> Panel
    @ViewBuilder let tools: () -> Tools
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerTabBar) private var tabBar
    @Environment(\.readerBookToolbar) private var bookToolbar
    @Environment(\.readerControls) private var controls
    @Environment(\.layoutDirection) private var layoutDirection
    #if os(macOS)
    @Environment(\.readerPDFPane) private var pane
    @Environment(\.readerPDFComparisonMenu) private var comparisonMenu
    #endif
    @State private var width: CGFloat = 0
    @State private var preferredWidth: CGFloat?
    @GestureState private var adjustment: CGFloat = 0

    private var baseWidth: CGFloat { clamped(preferredWidth ?? min(350, width * 0.32)) }
    private var sidebarWidth: CGFloat { clamped(baseWidth + adjustment) }

    private var isVisible: Bool {
        #if os(macOS)
        pane?.isVisible ?? isActive
        #else
        isActive
        #endif
    }

    var body: some View {
        HStack(spacing: 0) {
            readerColumn.environment(\.layoutDirection, layoutDirection)
            if let section, isVisible, width > 0 {
                resizeHandle
                sidebar(section)
                    .frame(width: sidebarWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(.background, ignoresSafeAreaEdges: .vertical)
                    .environment(\.layoutDirection, layoutDirection)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .environment(\.layoutDirection, .leftToRight)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        #if os(macOS)
        .toolbar {
            if isActive, controls?.hidden != true {
                ToolbarItem(placement: .principal) {
                    ReaderWindowToolbarStrip { toolbarItems }
                }
            }
        }
        #endif
    }

    private var readerColumn: some View {
        VStack(spacing: 0) {
            #if !os(macOS)
            if isActive, controls?.hidden != true { toolbar }
            #endif
            if let tabBar { tabBar }
            reader().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    #if !os(macOS)
    private var toolbar: some View {
        ScrollView(.horizontal) {
            toolbarItems
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .fixedSize(horizontal: false, vertical: true)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityIdentifier("ReaderToolbar")
    }
    #endif

    private var toolbarItems: some View {
        HStack(spacing: 12) {
            if let bookToolbar { bookToolbar }
            tools()
            #if os(macOS)
            if let comparisonMenu { comparisonMenu }
            #endif
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
    }

    private var resizeHandle: some View {
        Rectangle().fill(.quaternary)
            .frame(width: 1)
            .ignoresSafeArea(.container, edges: .vertical)
            .frame(width: 10)
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($adjustment) { value, offset, _ in offset = -value.translation.width }
                .onEnded { value in preferredWidth = clamped(baseWidth - value.translation.width) })
            .accessibilityLabel("Reader Sidebar Width")
            .accessibilityValue("\(Int(sidebarWidth))")
            .accessibilityAdjustableAction { direction in
                if direction == .increment { preferredWidth = clamped(baseWidth + 24) }
                if direction == .decrement { preferredWidth = clamped(baseWidth - 24) }
            }
    }

    private func sidebar(_ current: ReaderSidebarSection) -> some View {
        let selected = Binding(get: { section ?? current }, set: { section = $0 })
        let compact = sidebarWidth < 210
        return VStack(spacing: 0) {
            HStack {
                if compact {
                    Picker("Reader Sections", selection: selected) {
                        ForEach(sections) { item in
                            Label(item.title, systemImage: item.icon).tag(item)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                } else {
                    Label(current.title, systemImage: current.icon).font(.headline)
                }
                Spacer()
                Button("Close Reader Sidebar", systemImage: "xmark") { section = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding([.horizontal, .top], 12)
            if !compact {
                Picker("Reader Sections", selection: selected) {
                    ForEach(sections) { item in
                        Image(systemName: item.icon).accessibilityLabel(item.title).help(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(10)
            }
            Divider()
            panel(current) {}
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReaderSidebar")
    }

    private func clamped(_ proposed: CGFloat) -> CGFloat {
        let maximum = min(470, max(0, (width - 10) * 0.5))
        return min(max(min(248, maximum), proposed), maximum)
    }
}

@MainActor
struct ReaderBookmarkPanel {
    let bookmarks: [ReaderBookmark]
    var select: ((ReaderBookmark) -> Void)?
    var remove: ((ReaderBookmark) -> Void)?

    @ViewBuilder
    func content(afterSelection: @escaping () -> Void = {}, interactive: Bool = true) -> some View {
        if bookmarks.isEmpty {
            ContentUnavailableView("No Bookmarks", systemImage: "bookmark")
        } else {
            List(bookmarks.sorted { $0.createdAt > $1.createdAt }) { bookmark in
                if interactive, let select {
                    Button(bookmark.title) {
                        select(bookmark)
                        afterSelection()
                    }
                    .contextMenu {
                        if let remove {
                            Button("Remove Bookmark", role: .destructive) { remove(bookmark) }
                        }
                    }
                } else {
                    Text(bookmark.title)
                }
            }
        }
    }
}

struct ReaderBookMarkLabel: View {
    let mark: ReaderTextMark

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(mark.location.quote ?? String(localized: "Highlighted Text")).lineLimit(3)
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
