#if os(macOS)
import Observation
import SwiftUI

@MainActor
@Observable
final class ReaderPDFSplitFocus {
    enum Side { case primary, comparison }
    private(set) var side = Side.primary

    func select(_ side: Side, capturingWith writer: ReaderReadingPositionWriter? = nil) {
        guard self.side != side else { return }
        writer?.captureVisibleReadingPositions()
        self.side = side
    }
}

struct ReaderPDFPaneContext {
    static let headerHeight: CGFloat = 32
    let side: ReaderPDFSplitFocus.Side
    let focus: ReaderPDFSplitFocus
    let isVisible: Bool
    let positionWriter: ReaderReadingPositionWriter
    let isBelowPrimary: Bool

    @MainActor var isReading: Bool { isVisible && focus.side == side }

    func toolbarTopInset(titlebarHeight: CGFloat) -> CGFloat {
        // The split host and its overlaid pane header each reserve the window's top inset.
        (isBelowPrimary ? 0 : titlebarHeight * 2) + Self.headerHeight
    }

    @MainActor func activate() {
        if isVisible { focus.select(side, capturingWith: positionWriter) }
    }
}

extension EnvironmentValues {
    @Entry var readerPDFPane: ReaderPDFPaneContext? = nil
    @Entry var readerPDFComparisonMenu: AnyView? = nil
    @Entry var readerPDFSplitOptions: ReaderPDFSplitOptions? = nil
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
}

struct ReaderPDFSplitView: View {
    let tab: ReaderTabs.Book
    let books: [ReaderBook]
    let positionWriter: ReaderReadingPositionWriter
    let setComparison: (ReaderBook?) -> Void
    @Environment(\.readerTabIsActive) private var isTabActive
    @Environment(\.readerControls) private var controls
    @Environment(\.readerWindowTitlebarHeight) private var windowTitlebarHeight
    @State private var focus = ReaderPDFSplitFocus()
    @State private var choosingPDF = false
    @State private var search = ""
    @State private var primaryPosition: ReaderLocation?
    @State private var comparisonPosition: ReaderLocation?
    @State private var comparisonStart: ReaderLocation?
    @State private var splitDirection: ReaderPDFSplitLayout = .vertical

    private var comparison: ReaderBook? {
        books.first { $0.id == tab.comparisonID && $0.format == .pdf && $0.removedAt == nil }
    }

    private var candidates: [ReaderBook] {
        books.filter {
            $0.id != tab.id && $0.format == .pdf && $0.removedAt == nil
                && (search.isEmpty || $0.title.localizedStandardContains(search) || $0.author.localizedStandardContains(search))
        }.sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    var body: some View {
        Group {
            if splitDirection == .horizontal {
                VSplitView { panes }
            } else {
                HSplitView { panes }
            }
        }
        .environment(\.readerPDFComparisonMenu, AnyView(comparisonMenu))
        .environment(\.readerPDFSplitOptions, ReaderPDFSplitOptions(
            layout: comparison == nil ? .none : splitDirection, select: selectSplitLayout))
        .sheet(isPresented: $choosingPDF) { chooser }
        .onChange(of: isTabActive) { _, active in if !active { choosingPDF = false } }
        .onChange(of: tab.comparisonID) { _, id in
            comparisonPosition = nil
            if id == nil { focus.select(.primary) }
        }
    }

    @ViewBuilder
    private var panes: some View {
        pane(.primary, bookID: tab.id, title: tab.title)
        if let comparison {
            pane(.comparison, bookID: comparison.id, title: comparison.title)
        }
    }

    private func selectSplitLayout(_ layout: ReaderPDFSplitLayout) {
        if layout == .none {
            guard comparison != nil else { return }
            positionWriter.captureVisibleReadingPositions()
            setComparison(nil)
        } else if splitDirection != layout || comparison == nil {
            positionWriter.captureVisibleReadingPositions()
            splitDirection = layout
            if comparison == nil, let book = books.first(where: { $0.id == tab.id }) {
                comparisonStart = primaryPosition
                setComparison(book)
            }
        }
    }

    private var comparisonMenu: some View {
        Menu("Compare PDFs", systemImage: "rectangle.split.2x1") {
            Button("Open Same PDF Side by Side") {
                guard let book = books.first(where: { $0.id == tab.id }) else { return }
                positionWriter.captureVisibleReadingPositions()
                comparisonStart = primaryPosition
                splitDirection = .vertical
                setComparison(book)
            }
            .disabled(comparison?.id == tab.id)
            Button("Choose Another PDF…") {
                search = ""
                choosingPDF = true
            }
            if comparison != nil {
                Divider()
                Button(focus.side == .primary ? "Focus Comparison Pane" : "Focus Primary Pane") {
                    focus.select(focus.side == .primary ? .comparison : .primary, capturingWith: positionWriter)
                }
                Button("Close Comparison Pane", systemImage: "rectangle.righthalf.inset.filled") {
                    selectSplitLayout(.none)
                }
            }
        }
    }

    private func pane(_ side: ReaderPDFSplitFocus.Side, bookID: String, title: String) -> some View {
        let context = ReaderPDFPaneContext(side: side, focus: focus, isVisible: isTabActive, positionWriter: positionWriter,
                                           isBelowPrimary: splitDirection == .horizontal && side == .comparison)
        let split = comparison != nil
        let page = (side == .primary ? primaryPosition : comparisonPosition)?.pageIndex
        let initialLocation = side == .primary ? primaryPosition : comparisonPosition ?? comparisonStart
        return ReaderBookView(bookID: bookID, positionWriter: positionWriter,
                              initialLocation: initialLocation,
                              canWritePosition: { context.isReading }, onViewportLocation: { location in
            if side == .primary && primaryPosition != location { primaryPosition = location }
            if side == .comparison && comparisonPosition != location { comparisonPosition = location }
        })
        .id(bookID)
        .environment(\.readerTabIsActive, context.isReading)
        .environment(\.readerPDFPane, split ? context : nil)
        .frame(minWidth: split && splitDirection == .vertical ? 235 : 0, maxWidth: .infinity,
               minHeight: split && splitDirection == .horizontal ? 195 : 0, maxHeight: .infinity)
        // Each split pane is hosted in its own AppKit view with its own top safe area.
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .top) {
            if split, controls?.hidden != true {
                paneHeader(title, page: page, context: context)
                    .padding(.top, context.isBelowPrimary ? 0 : windowTitlebarHeight)
            }
        }
    }

    private func paneHeader(_ title: String, page: Int?, context: ReaderPDFPaneContext) -> some View {
        Button { context.activate() } label: {
            HStack {
                Label(title, systemImage: context.isReading ? "smallcircle.filled.circle" : "circle")
                    .lineLimit(1)
                Spacer(minLength: 5)
                if let page { Text("Page \(page + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .frame(height: ReaderPDFPaneContext.headerHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(context.isReading ? Color.primary : Color.secondary)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityLabel(context.side == .primary ? "Primary pane, \(title)" : "Comparison pane, \(title)")
        .accessibilityValue(page.map { String(localized: "Page \($0 + 1)") } ?? "")
        .accessibilityAddTraits(context.isReading ? .isSelected : [])
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose Another PDF").font(.headline)
            TextField("Search PDF titles or authors", text: $search)
                .textFieldStyle(.roundedBorder)
            if candidates.isEmpty {
                ContentUnavailableView("No PDFs Found", systemImage: "doc.text.magnifyingglass")
            } else {
                List(candidates) { book in
                    Button {
                        positionWriter.captureVisibleReadingPositions()
                        comparisonStart = nil
                        setComparison(book)
                        choosingPDF = false
                    } label: {
                        VStack(alignment: .leading) {
                            Text(book.title)
                            if !book.author.isEmpty { Text(book.author).font(.caption).foregroundStyle(.secondary) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            Button("Cancel", role: .cancel) { choosingPDF = false }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding()
        .frame(width: 400, height: 365)
    }
}
#endif
