import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

@MainActor
@Observable
final class ReaderPDFSplitFocus {
    enum Side: String, Identifiable {
        case primary, comparison
        var id: Self { self }
    }

    private(set) var side = Side.primary
    var syncEnabled = false

    @ObservationIgnored private weak var primaryView: ReaderPDFNavigationView?
    @ObservationIgnored private weak var comparisonView: ReaderPDFNavigationView?
    @ObservationIgnored private var syncScheduled = false

    func attach(_ view: ReaderPDFNavigationView, to side: Side) {
        switch side {
        case .primary: primaryView = view
        case .comparison: comparisonView = view
        }
        scheduleSync(from: self.side)
    }

    func detach(_ view: ReaderPDFNavigationView, from side: Side) {
        switch side {
        case .primary: if primaryView === view { primaryView = nil }
        case .comparison: if comparisonView === view { comparisonView = nil }
        }
    }

    func scheduleSync(from side: Side) {
        guard syncEnabled, self.side == side, !syncScheduled else { return }
        syncScheduled = true
        Task {
            syncScheduled = false
            guard syncEnabled, let primaryView, let comparisonView else { return }
            let side = self.side
            let source = side == .primary ? primaryView : comparisonView
            let target = side == .primary ? comparisonView : primaryView
            guard source.window != nil, target.window != nil else { return }
            if let viewport = source.comparisonViewport { target.applyComparisonViewport(viewport) }
        }
    }

    func select(_ side: Side, capturingWith writer: ReaderReadingPositionWriter? = nil) {
        guard self.side != side else { return }
        writer?.captureVisibleReadingPositions()
        self.side = side
    }
}

struct ReaderPDFPaneContext {
    let side: ReaderPDFSplitFocus.Side
    let focus: ReaderPDFSplitFocus
    let isVisible: Bool
    let positionWriter: ReaderReadingPositionWriter

    @MainActor var isReading: Bool { isVisible && focus.side == side }

    @MainActor func activate() {
        if isVisible { focus.select(side, capturingWith: positionWriter) }
    }
}

struct ReaderPDFSplitToolbar: PreferenceKey {
    typealias Side = ReaderPDFSplitFocus.Side
    static var defaultValue: [Side: AnyView] { [:] }

    static func reduce(value: inout [Side: AnyView], nextValue: () -> [Side: AnyView]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

struct ReaderPDFSplitNavigation: PreferenceKey {
    typealias Side = ReaderPDFSplitFocus.Side
    static var defaultValue: [Side: AnyView] { [:] }

    static func reduce(value: inout [Side: AnyView], nextValue: () -> [Side: AnyView]) {
        value.merge(nextValue()) { _, latest in latest }
    }
}

struct ReaderPDFLayoutSidebar: PreferenceKey {
    static var defaultValue: AnyView? { nil }

    static func reduce(value: inout AnyView?, nextValue: () -> AnyView?) {
        if let sidebar = nextValue() { value = sidebar }
    }
}

extension EnvironmentValues {
    #if os(macOS)
    @Entry var readerPDFSaveAsState: ReaderPDFView.SaveAsState? = nil
    #endif
    @Entry var readerPDFPane: ReaderPDFPaneContext? = nil
    @Entry var readerPDFComparisonMenu: AnyView? = nil
    #if os(macOS)
    @Entry var readerPDFSplitOptions: ReaderPDFSplitOptions? = nil
    @Entry var readerPDFUsesSharedToolbar = false
    @Entry var readerPDFSidebarInsets = PDFSidebarInsets()
    #endif
}

enum ReaderPDFSplitLayout: String, CaseIterable, Identifiable {
    case none, vertical, horizontal

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .none: "No Split"
        case .vertical: "Vertical"
        case .horizontal: "Horizontal"
        }
    }

    var icon: String {
        switch self {
        case .none: "macwindow"
        case .vertical: "rectangle.split.2x1"
        case .horizontal: "rectangle.split.1x2"
        }
    }
}

struct ReaderPDFSplitOptions {
    let layout: ReaderPDFSplitLayout
    let select: (ReaderPDFSplitLayout) -> Void
    let showsSidebar: Binding<Bool>
    let navigationSection: Binding<ReaderSidebarSection?>
    let documents: AnyView
}

struct ReaderPDFSplitView: View {
    let tab: ReaderTabs.Book
    let books: [ReaderBook]
    let positionWriter: ReaderReadingPositionWriter
    let setComparison: (ReaderBook?) -> Void
    let setPrimary: (ReaderBook) -> Void
    let chooseComparison: () -> Void
    let importComparison: (ReaderImportSource) async throws -> ReaderBook
    @Environment(\.readerTabIsActive) private var isTabActive
    @Environment(\.readerControls) private var controls
    #if os(macOS)
    @Environment(\.readerPDFToolbarVisible) private var toolbarVisible
    @Environment(\.readerWindowTitlebarHeight) private var windowTitlebarHeight
    #else
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.readerHandoffInbox) private var handoffInbox
    @State private var focus = ReaderPDFSplitFocus()
    @State private var showsLayoutSidebar = false
    @State private var navigationSection: ReaderSidebarSection?
    @State private var replacingPane: ReaderPDFSplitFocus.Side?
    @State private var importingPDF = false
    @State private var importTask: Task<Void, Never>?
    @State private var importError: String?
    @State private var search = ""
    #if os(macOS)
    // Seeds for a future pane, not layout inputs for the current scroll.
    @MainActor private final class PanePositions {
        let primarySave = ReaderPDFView.SaveAsState()
        let comparisonSave = ReaderPDFView.SaveAsState()
        var primary: ReaderLocation?
        var comparison: ReaderLocation?
    }
    @State private var positions = PanePositions()
    private var primaryPosition: ReaderLocation? {
        get { positions.primary }
        nonmutating set { positions.primary = newValue }
    }
    private var comparisonPosition: ReaderLocation? {
        get { positions.comparison }
        nonmutating set { positions.comparison = newValue }
    }
    #else
    @State private var primaryPosition: ReaderLocation?
    @State private var comparisonPosition: ReaderLocation?
    #endif
    @State private var comparisonStart: ReaderLocation?
    @State private var splitDirection: ReaderPDFSplitLayout = .vertical
    #if os(macOS)
    @State private var toolbarHeight: CGFloat = ReaderPresentation.toolbarHeight
    #endif

    private var comparison: ReaderBook? {
        tab.comparisonFile?.book ?? books.first { $0.id == tab.comparisonID && $0.format == .pdf && $0.removedAt == nil }
    }

    private var primary: ReaderBook? {
        if let direct = tab.direct, tab.replacementPDFID == nil { return direct.book }
        return books.first { $0.id == tab.primaryPDFID && $0.removedAt == nil }
    }

    private var isSplit: Bool { tab.comparison != .none }
    private var isChoosingPDF: Bool { isSplit && comparison == nil }
    private var layoutSidebarVisible: Bool { showsLayoutSidebar && isTabActive }
    private var navigationSidebarVisible: Bool { isSplit && isTabActive && navigationSection != nil }
    private let sidebarWidth: CGFloat = 288
    private var coveredWidth: CGFloat { layoutSidebarVisible || navigationSidebarVisible ? sidebarWidth : 0 }
    @Namespace private var paneSpace

    private func candidates(for side: ReaderPDFSplitFocus.Side) -> [ReaderBook] {
        let currentID = side == .primary ? tab.primaryPDFID : comparison?.id
        return books.filter {
            $0.id != currentID && (side == .primary || $0.id != tab.primaryPDFID)
                && $0.format == .pdf && $0.removedAt == nil
                && (search.isEmpty || $0.title.localizedStandardContains(search) || $0.author.localizedStandardContains(search))
        }.sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    var body: some View {
        splitContent
        .environment(\.readerPDFComparisonMenu, AnyView(comparisonMenu))
        .sheet(item: $replacingPane, onDismiss: cancelImport) { side in
            chooser(side)
                #if os(macOS)
                .frame(width: 420, height: 360)
                #else
                .presentationDetents([.medium, .large])
                #endif
        }
        .onChange(of: handoffInbox?.pending?.id, initial: true) {
            if handoffInbox?.pending?.payload.generation.bookID == tab.primaryPDFID {
                focus.select(.primary, capturingWith: positionWriter)
            }
        }
        .onChange(of: isSplit) { _, split in
            if !split {
                cancelImport()
                replacingPane = nil
                focus.select(.primary)
                focus.syncEnabled = false
                comparisonPosition = nil
                comparisonStart = nil
            }
        }
        .onDisappear {
            cancelImport()
        }
    }

    @ViewBuilder private var splitContent: some View {
        #if os(macOS)
        let topInset = controls?.hidden == true ? 0 : windowTitlebarHeight + (toolbarVisible ? toolbarHeight : 0)
        Group {
            if splitDirection == .horizontal {
                VSplitView { panes }
            } else {
                HSplitView { panes }
            }
        }
        .coordinateSpace(name: paneSpace)
        .padding(.top, isTabActive ? topInset : 0)
        .overlayPreferenceValue(ReaderPDFLayoutSidebar.self) { sidebar in
            if layoutSidebarVisible, let sidebar {
                sidebarColumn(sidebar, width: sidebarWidth)
                    .padding(.top, topInset)
            }
        }
        .overlayPreferenceValue(ReaderPDFSplitNavigation.self) { navigation in
            if navigationSidebarVisible {
                let bookID = focus.side == .primary ? tab.primaryPDFID : comparison?.id
                sidebarColumn(navigation[focus.side], width: sidebarWidth)
                    .padding(.top, topInset)
                    .id(SidebarDocument(side: focus.side, bookID: bookID))
            }
        }
        .overlayPreferenceValue(ReaderPDFSplitToolbar.self) { toolbars in
            if isTabActive, let toolbar = toolbars[focus.side] ?? toolbars[.primary] ?? toolbars[.comparison] {
                toolbar
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolbarHeight = $0 }
                    .opacity(toolbarVisible ? 1 : 0)
                    .allowsHitTesting(toolbarVisible)
                    .accessibilityHidden(!toolbarVisible)
                    .padding(.top, windowTitlebarHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.readerPDFUsesSharedToolbar, true)
        .environment(\.readerPDFSplitOptions, ReaderPDFSplitOptions(
            layout: isSplit ? splitDirection : .none, select: selectSplitLayout,
            showsSidebar: Binding(get: { showsLayoutSidebar }, set: { shown in
                if shown { navigationSection = nil }
                showsLayoutSidebar = shown
            }),
            navigationSection: Binding(get: { navigationSection }, set: { section in
                if section != nil { showsLayoutSidebar = false }
                navigationSection = section
            }),
            documents: AnyView(splitDocuments)))
        #else
        let stacked = splitDirection == .horizontal || horizontalSizeClass == .compact
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            pane(.primary, bookID: tab.primaryPDFID)
            if isSplit {
                Divider()
                if let comparison {
                    pane(.comparison, bookID: comparison.id)
                }
            }
        }
        #endif
    }

    #if os(macOS)
    private struct SidebarDocument: Hashable {
        let side: ReaderPDFSplitFocus.Side
        let bookID: String?
    }

    private func sidebarColumn(_ content: AnyView?, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            ZStack {
                Rectangle().fill(.background)
                content
            }
            .frame(width: width - 1)
            Divider()
        }
        .background { ReaderPDFOverlayRegion().accessibilityHidden(true) }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var panes: some View {
        pane(.primary, bookID: tab.primaryPDFID)
        if isChoosingPDF {
            chooser(.comparison)
                .frame(minWidth: splitDirection == .vertical ? 235 : 0, maxWidth: .infinity,
                       minHeight: splitDirection == .horizontal ? 195 : 0, maxHeight: .infinity)
        } else if let comparison {
            pane(.comparison, bookID: comparison.id)
        }
    }

    #endif

    private func selectSplitLayout(_ layout: ReaderPDFSplitLayout) {
        if layout == .none {
            guard isSplit else { return }
            focusPrimary()
            setComparison(nil)
        } else if splitDirection != layout || !isSplit {
            splitDirection = layout
            if isSplit { positionWriter.captureVisibleReadingPositions() }
            else { showChooser() }
        }
    }

    private func focusPrimary() {
        positionWriter.captureVisibleReadingPositions()
        focus.select(.primary)
    }

    private func showChooser() {
        #if os(iOS)
        changePDF(in: .comparison)
        #else
        if isSplit {
            changePDF(in: .comparison)
        } else {
            focusPrimary()
            search = ""
            importError = nil
            chooseComparison()
        }
        #endif
    }

    private func changePDF(in side: ReaderPDFSplitFocus.Side) {
        guard importTask == nil else { return }
        search = ""
        importError = nil
        replacingPane = side
    }

    private func open(_ book: ReaderBook, in side: ReaderPDFSplitFocus.Side) {
        positionWriter.captureVisibleReadingPositions()
        if side == .primary {
            if tab.primaryPDFID != book.id { primaryPosition = nil }
            setPrimary(book)
        } else if comparison?.id != book.id {
            comparisonPosition = nil
            comparisonStart = book.id == tab.primaryPDFID ? primaryPosition : nil
            setComparison(book)
        }
        replacingPane = nil
    }

    private func dismissChooser() {
        cancelImport()
        if replacingPane != nil { replacingPane = nil }
        else { selectSplitLayout(.none) }
    }

    private func cancelImport() {
        importTask?.cancel()
        importTask = nil
        importingPDF = false
        importError = nil
    }

    private func importSelectedPDF(_ result: Result<URL, Error>, into side: ReaderPDFSplitFocus.Side) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let url):
            let source = ReaderImportSource(url)
            importError = nil
            importTask = Task {
                do {
                    let book = try await importComparison(source)
                    guard !Task.isCancelled else { return }
                    open(book, in: side)
                } catch {
                    guard !Task.isCancelled else { return }
                    importError = error.localizedDescription
                }
                importTask = nil
            }
        }
    }

    private var comparisonMenu: some View {
        Menu("Compare PDFs", systemImage: "rectangle.split.2x1") {
            Button("Open Same PDF Side by Side") {
                guard let primary else { return }
                if !isSplit { splitDirection = .vertical }
                cancelImport()
                open(primary, in: .comparison)
            }
            .disabled(comparison?.id == primary?.id)
            Button("Choose Another PDF…", action: showChooser)
                .disabled(isChoosingPDF)
            if isSplit {
                Button("Change Primary PDF") { changePDF(in: .primary) }
                Picker("Split View", selection: $splitDirection) {
                    Text(ReaderPDFSplitLayout.vertical.title).tag(ReaderPDFSplitLayout.vertical)
                    Text(ReaderPDFSplitLayout.horizontal.title).tag(ReaderPDFSplitLayout.horizontal)
                }
                #if os(iOS)
                .disabled(horizontalSizeClass == .compact)
                #endif
                syncToggle
                Divider()
                if !isChoosingPDF {
                    Button(focus.side == .primary ? "Focus Comparison Pane" : "Focus Primary Pane") {
                        focus.select(focus.side == .primary ? .comparison : .primary, capturingWith: positionWriter)
                    }
                }
                Button("Close Comparison Pane", systemImage: "rectangle.righthalf.inset.filled") {
                    selectSplitLayout(.none)
                }
            }
        }
    }

    private func pane(_ side: ReaderPDFSplitFocus.Side, bookID: String) -> some View {
        let context = ReaderPDFPaneContext(side: side, focus: focus, isVisible: isTabActive, positionWriter: positionWriter)
        let split = isSplit
        let initialLocation = side == .primary ? primaryPosition : comparisonPosition ?? comparisonStart
        #if os(macOS)
        return GeometryReader { proxy in
            let rect = proxy.frame(in: .named(paneSpace))
            let leading = max(0, min(rect.width, coveredWidth - rect.minX))
            paneDocument(side, bookID: bookID, initialLocation: initialLocation, context: context)
                .environment(\.readerPDFSidebarInsets, PDFSidebarInsets(leading: leading))
        }
        .frame(minWidth: split && splitDirection == .vertical ? 235 : 0, maxWidth: .infinity,
               minHeight: split && splitDirection == .horizontal ? 195 : 0, maxHeight: .infinity)
        #else
        return VStack(spacing: 0) {
            if split && controls?.hidden != true {
                let title = (side == .primary ? primary?.title : comparison?.title) ?? tab.title
                Button {
                    context.activate()
                } label: {
                    Label(title, systemImage: context.isReading ? "circle.inset.filled" : "circle")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .font(.caption)
                .padding(.horizontal, 12)
                .frame(minHeight: 28)
                .background(.bar)
                .accessibilityAddTraits(context.isReading ? .isSelected : [])
            }
            paneDocument(side, bookID: bookID, initialLocation: initialLocation, context: context)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }

    private func paneDocument(_ side: ReaderPDFSplitFocus.Side, bookID: String, initialLocation: ReaderLocation?,
                              context: ReaderPDFPaneContext) -> some View {
        let direct = side == .comparison ? tab.comparisonFile : (tab.replacementPDFID == nil ? tab.direct : nil)
        return ReaderBookView(bookID: direct?.book.id ?? bookID, positionWriter: positionWriter,
                              initialLocation: initialLocation,
                              canWritePosition: { context.isReading }, onViewportLocation: { location in
            if side == .primary && primaryPosition != location { primaryPosition = location }
            if side == .comparison && comparisonPosition != location { comparisonPosition = location }
        }, direct: direct)
        .readerDocumentScope(direct: direct)
        #if os(macOS)
        .environment(\.readerPDFSaveAsState, side == .primary ? positions.primarySave : positions.comparisonSave)
        #endif
        .id(direct.map { $0.id + ":" + $0.book.id } ?? bookID)
        .environment(\.readerTabIsActive, context.isReading)
        .environment(\.readerPDFPane, isSplit ? context : nil)
        .simultaneousGesture(TapGesture().onEnded { context.activate() }, isEnabled: isSplit)
        .simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { _ in context.activate() }, isEnabled: isSplit)
    }

    private func chooser(_ side: ReaderPDFSplitFocus.Side) -> some View {
        let candidates = candidates(for: side)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Choose PDF")
                    .font(.headline)
                Spacer(minLength: 8)
                Button(replacingPane != nil ? "Cancel" : "Close Split", systemImage: "xmark", action: dismissChooser)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("ReaderPDFDismissComparisonChooser")
            }
            ViewThatFits(in: .horizontal) {
                HStack { chooserFileButtons(side) }
                VStack(alignment: .leading, spacing: 6) { chooserFileButtons(side) }
            }
            if let importError {
                Text(importError).font(.caption).foregroundStyle(.secondary)
            }
            TextField("Search PDF titles or authors", text: $search)
                .textFieldStyle(.roundedBorder)
            if candidates.isEmpty {
                Text(search.isEmpty ? "No other PDFs in your library" : "No matching PDFs")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List(candidates) { book in
                    Button { open(book, in: side) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: "doc.richtext").foregroundStyle(.secondary)
                            VStack(alignment: .leading) {
                                Text(book.title)
                                if !book.author.isEmpty { Text(book.author).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.inset)
                .disabled(importTask != nil)
            }
        }
        .padding(16)
        .background(.background)
        .accessibilityIdentifier("ReaderPDFComparisonChooser")
        .fileImporter(isPresented: $importingPDF, allowedContentTypes: [.pdf]) { importSelectedPDF($0, into: side) }
    }

    @ViewBuilder
    private func chooserFileButtons(_ side: ReaderPDFSplitFocus.Side) -> some View {
        Button("Open PDF…", systemImage: "folder") { importingPDF = true }
            .buttonStyle(.bordered)
            .disabled(importTask != nil)
            .accessibilityIdentifier("ReaderPDFImportComparison")
        if importTask != nil { ProgressView().controlSize(.small) }
        if side == .comparison, let primary {
            Button("Use Current PDF") { open(primary, in: side) }
                .disabled(importTask != nil)
        }
    }
    private var syncToggle: some View {
        Toggle("Sync scroll and zoom", isOn: Binding(
            get: { focus.syncEnabled },
            set: { focus.syncEnabled = $0 }
        ))
        .disabled(comparison == nil)
        .accessibilityIdentifier("ReaderPDFSyncScrollZoom")
    }

    #if os(macOS)
    private var splitDocuments: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                coverColumn(primary, side: .primary)
                coverColumn(comparison, side: .comparison)
            }
            syncToggle
        }
    }

    private func coverColumn(_ book: ReaderBook?, side: ReaderPDFSplitFocus.Side) -> some View {
        let isSelected = focus.side == side
        return VStack(spacing: 6) {
            Button {
                if book == nil { changePDF(in: side) }
                else { focus.select(side, capturingWith: positionWriter) }
            } label: {
                Group {
                    if let data = book?.coverPreview, let image = NSImage(data: data) {
                        Image(nsImage: image).resizable().scaledToFit()
                    } else {
                        Image(systemName: book == nil ? "doc.badge.plus" : "doc.richtext")
                            .font(.title).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 136)
                .background(.quaternary.opacity(0.25), in: .rect(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.24))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(book?.title ?? String(appLocalized: "Choose PDF"))
            .accessibilityLabel(book?.title ?? String(appLocalized: "Choose PDF"))
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            Button("Change") { changePDF(in: side) }
                .buttonStyle(.link)
                .accessibilityLabel(side == .primary ? "Change Primary PDF" : "Change Comparison PDF")
                .accessibilityIdentifier(side == .primary ? "ReaderPDFChangePrimary" : "ReaderPDFChangeComparison")
        }
        .frame(maxWidth: .infinity)
    }
    #endif
}
