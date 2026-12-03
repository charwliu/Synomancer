import SwiftUI

enum ReaderSidebarSection: String, CaseIterable, Identifiable {
    case contents, bookmarks, annotations, pages, search

    var id: Self { self }

    var title: String {
        switch self {
        case .contents: String(localized: "Contents")
        case .bookmarks: String(localized: "Bookmarks")
        case .annotations: String(localized: "Annotations")
        case .pages: String(localized: "Pages")
        case .search: String(localized: "Search")
        }
    }

    var icon: String {
        switch self {
        case .contents: "list.bullet.indent"
        case .bookmarks: "bookmark"
        case .annotations: "highlighter"
        case .pages: "rectangle.grid.2x2"
        case .search: "magnifyingglass"
        }
    }
}

struct ReaderSidebarToggle: View {
    @Binding var section: ReaderSidebarSection?

    var body: some View {
        Button("Reader Sidebar", systemImage: "sidebar.trailing") {
            section = section == nil ? .contents : nil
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

struct ReaderSidebarLayout<Reader: View, Panel: View>: View {
    @Binding var section: ReaderSidebarSection?
    let sections: [ReaderSidebarSection]
    @ViewBuilder let reader: () -> Reader
    @ViewBuilder let panel: (ReaderSidebarSection, @escaping () -> Void) -> Panel
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerControls) private var controls
    @State private var width: CGFloat = 0
    @State private var preferredWidth: CGFloat?
    @GestureState private var adjustment: CGFloat = 0

    private var docked: Bool { width >= 640 }
    private var visible: Bool { section != nil && isActive && controls?.hidden != true }
    private var baseWidth: CGFloat { preferredWidth ?? min(350, width * 0.32) }
    private var sidebarWidth: CGFloat { clamped(baseWidth + adjustment) }

    var body: some View {
        HStack(spacing: 0) {
            reader().frame(maxWidth: .infinity, maxHeight: .infinity)
            if docked && visible {
                resizeHandle
                sidebar.frame(width: sidebarWidth)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .sheet(isPresented: Binding(get: { visible && width > 0 && !docked }, set: { presented in
            if !presented && isActive && !docked && controls?.hidden != true { section = nil }
        })) {
            sidebar
                .frame(minWidth: 280, minHeight: 380)
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
        }
    }

    private var resizeHandle: some View {
        Rectangle().fill(.quaternary)
            .frame(width: 1)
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

    private var sidebar: some View {
        let current = section ?? .contents
        return VStack(spacing: 0) {
            HStack {
                Label(current.title, systemImage: current.icon).font(.headline)
                Spacer()
                Button("Close Reader Sidebar", systemImage: "xmark") { section = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding([.horizontal, .top], 12)
            Picker("Reader Sections", selection: Binding(get: { current }, set: { section = $0 })) {
                ForEach(sections) { item in
                    Image(systemName: item.icon).accessibilityLabel(item.title).help(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(10)
            Divider()
            panel(current) { if !docked { section = nil } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.background)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ReaderSidebar")
    }

    private func clamped(_ proposed: CGFloat) -> CGFloat {
        min(max(248, proposed), min(470, width * 0.5))
    }
}

@MainActor
struct ReaderBookmarkPanel {
    let bookmarks: [ReaderBookmark]
    let select: (ReaderBookmark) -> Void
    let remove: (ReaderBookmark) -> Void

    @ViewBuilder
    func content(afterSelection: @escaping () -> Void) -> some View {
        if bookmarks.isEmpty {
            ContentUnavailableView("No Bookmarks", systemImage: "bookmark")
        } else {
            List(bookmarks.sorted { $0.createdAt > $1.createdAt }) { bookmark in
                Button(bookmark.title) {
                    select(bookmark)
                    afterSelection()
                }
                .contextMenu {
                    Button("Remove Bookmark", role: .destructive) { remove(bookmark) }
                }
            }
        }
    }
}
