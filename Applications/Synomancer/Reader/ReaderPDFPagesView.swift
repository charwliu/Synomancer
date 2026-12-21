import CoreTransferable
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

private struct ReaderPDFPageDrag: Codable, Transferable {
    let sidebar: UUID
    let page: String
    let selection: Set<String>

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json).visibility(.ownProcess)
    }
}

struct ReaderPDFPagesView: View {
    let document: PDFDocument
    let pageIDs: [String]
    let currentID: String?
    let canEdit: Bool
    let canExport: Bool
    let isSaving: Bool
    @Binding var selection: Set<String>
    var open: (String) -> Void
    var change: (ReaderPDFEditing.Change) -> Void
    var extract: (Set<String>) -> Void
    @State private var dragSidebar = UUID()
    @State private var dropTarget: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if canEdit {
                HStack {
                    Button("Select All") { selection = Set(pageIDs) }
                    Button("Deselect All") { selection.removeAll() }
                    Spacer()
                    if isSaving { ProgressView().controlSize(.small) }
                    Menu("Pages") {
                        Button("Rotate Left", systemImage: "rotate.left") { change(.rotate(selection, -90)) }
                            .disabled(selection.isEmpty)
                        Button("Rotate Right", systemImage: "rotate.right") { change(.rotate(selection, 90)) }
                            .disabled(selection.isEmpty)
                        Button("Move Earlier", systemImage: "arrow.up") { change(.move(selection, .earlier)) }
                            .disabled(selection.isEmpty)
                        Button("Move Later", systemImage: "arrow.down") { change(.move(selection, .later)) }
                            .disabled(selection.isEmpty)
                        if let currentID {
                            Button("Insert Blank Page", systemImage: "plus.rectangle.on.rectangle") {
                                change(.blank(after: currentID))
                            }
                        }
                        Button("Export Selected Pages", systemImage: "square.and.arrow.up") { extract(selection) }
                            .disabled(selection.isEmpty || !canExport)
                        Button("Delete Selected Pages", systemImage: "trash", role: .destructive) {
                            change(.delete(selection))
                        }
                        .disabled(selection.isEmpty || selection.count >= pageIDs.count)
                    }.disabled(isSaving)
                }
                .padding(.horizontal)
                .padding(.top)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 138), spacing: 12)], spacing: 12) {
                    ForEach(Array(pageIDs.enumerated()), id: \.element) { index, id in
                        if let page = document.page(at: index) {
                            VStack(spacing: 5) {
                                thumbnail(page, id: id, index: index)
                                if canEdit {
                                    Toggle(page.label ?? String(index + 1), isOn: Binding(
                                        get: { selection.contains(id) },
                                        set: { active in
                                            if active { selection.insert(id) } else { selection.remove(id) }
                                        }))
                                    #if os(macOS)
                                    .toggleStyle(.checkbox)
                                    #else
                                    .toggleStyle(.button)
                                    #endif
                                } else {
                                    Text(page.label ?? String(index + 1)).font(.caption)
                                }
                            }
                            .padding(5)
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    @ViewBuilder
    private func thumbnail(_ page: PDFPage, id: String, index: Int) -> some View {
        let border = id == currentID || id == dropTarget ? Color.accentColor : Color.secondary.opacity(0.3)
        let button = Button {
            open(id)
        } label: {
            ReaderPDFThumbnail(page: page)
                .frame(width: 88, height: 112)
                .background(.background)
                .overlay {
                    RoundedRectangle(cornerRadius: 3)
                        .strokeBorder(border, lineWidth: id == dropTarget ? 3 : 1)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open page \(index + 1)")

        if canEdit, !isSaving, pageIDs.count > 1 {
            button
                .accessibilityHint("Drag to reorder pages")
                .draggable(ReaderPDFPageDrag(sidebar: dragSidebar, page: id, selection: selection))
                .dropDestination(for: ReaderPDFPageDrag.self) { items, _ in
                    dropTarget = nil
                    guard let item = items.first, item.sidebar == dragSidebar,
                          let order = ReaderPDFEditing.orderAfterDrop(in: pageIDs, dragged: item.page,
                                                                    selected: item.selection, onto: id) else { return false }
                    change(.reorder(order))
                    return true
                } isTargeted: { targeted in
                    if targeted { dropTarget = id }
                    else if dropTarget == id { dropTarget = nil }
                }
        } else {
            button
        }
    }
}

private struct ReaderPDFThumbnail: View {
    let page: PDFPage
    var size = CGSize(width: 176, height: 224)
    @State private var image: Image?

    var body: some View {
        Group {
            if let image { image.resizable().scaledToFit() }
            else { Color.secondary.opacity(0.12) }
        }
        .task(id: size) {
            // Scale the current preview while resizing, then render at the new pixel size.
            if image != nil {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            do { try await ReaderPDFRenderScheduler.shared.waitForForeground() }
            catch { return }
            let thumbnail = page.thumbnail(of: size, for: .cropBox)
            #if os(macOS)
            image = Image(nsImage: thumbnail)
            #else
            image = Image(uiImage: thumbnail)
            #endif
        }
    }
}

enum ReaderPDFPageExportDestination {
    case file, clipboard
}

#if os(macOS)
struct GridPaper: Identifiable {
    let id: String
    let width: Double
    let height: Double

    static let presets = [
        GridPaper(id: "A3", width: 297, height: 420),
        GridPaper(id: "A4", width: 210, height: 297),
        GridPaper(id: "A5", width: 148, height: 210),
        GridPaper(id: "B5", width: 176, height: 250),
        GridPaper(id: "US Letter", width: 215.9, height: 279.4),
        GridPaper(id: "US Legal", width: 215.9, height: 355.6),
        GridPaper(id: "Tabloid", width: 279.4, height: 431.8)
    ]

    private static func displayedSize(_ page: PDFPage) -> CGSize {
        let size = page.bounds(for: .cropBox).size
        return page.rotation.isMultiple(of: 180) ? size : CGSize(width: size.height, height: size.width)
    }

    static func dimensions(_ page: PDFPage) -> CGSize {
        let size = displayedSize(page)
        return CGSize(width: size.width * 25.4 / 72, height: size.height * 25.4 / 72)
    }

    static func thumbnailHeight(_ page: PDFPage, width: CGFloat) -> CGFloat {
        let size = displayedSize(page)
        guard size.width > 0, size.height > 0 else { return width }
        return max(1, width * size.height / size.width)
    }

    static func label(_ page: PDFPage) -> String {
        var size = dimensions(page)
        let preset = presets.first {
            abs($0.width - min(size.width, size.height)) < 0.6 && abs($0.height - max(size.width, size.height)) < 0.6
        }
        if let preset {
            size = size.width > size.height ? CGSize(width: preset.height, height: preset.width)
                : CGSize(width: preset.width, height: preset.height)
        }
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1))
        let dimensions = "\(size.width.formatted(format)) × \(size.height.formatted(format)) mm"
        return preset.map { "\($0.id) (\(dimensions))" } ?? dimensions
    }
}

struct GridResizeRequest: Identifiable {
    let id = UUID()
    let selected: Set<String>
    let size: CGSize
}

struct GridResizeSheet: View {
    private enum Scope { case all, selected, range }

    let request: GridResizeRequest
    let pageIDs: [String]
    let apply: (Set<String>, CGSize) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var paper = "A3"
    @State private var width: String
    @State private var height: String
    @State private var scope: Scope
    @State private var first = "1"
    @State private var last: String

    init(request: GridResizeRequest, pageIDs: [String], apply: @escaping (Set<String>, CGSize) -> Void) {
        self.request = request
        self.pageIDs = pageIDs
        self.apply = apply
        let format = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...1))
        _width = State(initialValue: request.size.width.formatted(format))
        _height = State(initialValue: request.size.height.formatted(format))
        _scope = State(initialValue: request.selected.isEmpty ? .all : .selected)
        _last = State(initialValue: String(pageIDs.count))
    }

    private var millimeters: CGSize? {
        if let preset = GridPaper.presets.first(where: { $0.id == paper }) {
            return CGSize(width: preset.width, height: preset.height)
        }
        guard let w = try? Double(width, format: .number, lenient: false),
              let h = try? Double(height, format: .number, lenient: false),
              (1...5080).contains(w), (1...5080).contains(h) else { return nil }
        return CGSize(width: w, height: h)
    }

    private var interval: Range<Int>? {
        guard let start = Int(first), let end = Int(last),
              start >= 1, start <= end, end <= pageIDs.count else { return nil }
        return (start - 1)..<end
    }

    private func submit() {
        guard let size = millimeters else { return }
        let ids: Set<String>
        switch scope {
        case .all: ids = Set(pageIDs)
        case .selected: ids = request.selected
        case .range:
            guard let interval else { return }
            ids = Set(pageIDs[interval])
        }
        guard !ids.isEmpty else { return }
        dismiss()
        apply(ids, CGSize(width: size.width * 72 / 25.4, height: size.height * 72 / 25.4))
    }

    private var preview: some View {
        let size = millimeters ?? request.size
        let scale = min(126 / max(1, size.width), 127 / max(1, size.height))
        return Canvas { context, bounds in
            let w = max(3, size.width * scale)
            let h = max(3, size.height * scale)
            let rect = CGRect(x: (bounds.width - w) / 2, y: 8, width: w, height: h)
            for layer in [2, 1, 0] {
                let frame = rect.insetBy(dx: CGFloat(layer) * w * 0.04, dy: 0).offsetBy(dx: 0, dy: CGFloat(-4 * layer))
                let path = Path(roundedRect: frame, cornerRadius: 4)
                context.fill(path, with: .color(Color(nsColor: .windowBackgroundColor)))
                context.fill(path, with: .color(.primary.opacity(0.11)))
                context.stroke(path, with: .color(.primary.opacity(0.22)), lineWidth: 1)
            }
            for row in [0, 1, 2, 3, 4, 5, 7, 8, 12, 13] {
                let length: CGFloat = row == 0 ? 0.23 : row >= 12 ? 0.31 : 0.76
                let x = row >= 12 ? rect.maxX - (0.12 + length) * w : rect.minX + 0.12 * w
                let line = CGRect(x: x, y: rect.minY + h * (0.09 + CGFloat(row) * 0.061),
                                  width: w * length, height: h * 0.03)
                context.fill(Path(roundedRect: line, cornerRadius: 2), with: .color(.primary.opacity(0.22)))
            }
        }
        .frame(width: 166, height: 137)
        .accessibilityHidden(true)
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.system(size: 10, weight: .semibold)).textCase(.uppercase)
            .foregroundStyle(.secondary).padding(.leading, 6)
    }

    private func option(_ value: Scope, _ title: LocalizedStringKey) -> some View {
        Button { scope = value } label: {
            HStack(spacing: 5) {
                Circle().strokeBorder(Color.accentColor, lineWidth: scope == value ? 3 : 1)
                    .background(Circle().fill(scope == value ? Color.white : Color.clear))
                    .frame(width: 12, height: 12)
                Text(title)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(scope == value ? .isSelected : [])
    }

    private func pageNumber(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        HStack(spacing: 2) {
            TextField(title, text: text).textFieldStyle(.plain).labelsHidden()
                .foregroundStyle(Int(text.wrappedValue).map { $0 >= 1 && $0 <= pageIDs.count } == true
                                 ? Color.primary : Color.red)
            Stepper(title, value: Binding(
                get: { min(pageIDs.count, max(1, Int(text.wrappedValue) ?? 1)) },
                set: { text.wrappedValue = String($0) }
            ), in: 1...max(1, pageIDs.count)).labelsHidden().controlSize(.small)
        }
        .padding(.horizontal, 4).frame(width: 57, height: 28)
        .background(.primary.opacity(0.09), in: .rect(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.18)))
        .disabled(scope != .range)
        .opacity(scope == .range ? 1 : 0.55)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("New Page Size")
            Menu {
                Picker("New Page Size", selection: $paper) {
                    ForEach(GridPaper.presets) { item in
                        if item.id == "US Letter" { Divider() }
                        Text(verbatim: item.id).tag(item.id)
                    }
                    Divider()
                    Text("Custom").tag("custom")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack {
                    if paper == "custom" { Text("Custom") } else { Text(verbatim: paper) }
                    Spacer()
                    Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 7).frame(height: 28)
                .background(.primary.opacity(0.09), in: .rect(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.primary.opacity(0.18)))
            }
            .menuStyle(.button).buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("New Page Size")
            if paper == "custom" {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Width (mm)").font(.caption)
                        TextField("Width (mm)", text: $width).labelsHidden()
                    }
                    Button("Swap Width and Height", systemImage: "arrow.left.arrow.right") {
                        (width, height) = (height, width)
                    }.labelStyle(.iconOnly)
                    VStack(alignment: .leading) {
                        Text("Height (mm)").font(.caption)
                        TextField("Height (mm)", text: $height).labelsHidden()
                    }
                }
                .textFieldStyle(.roundedBorder)
            }
            heading("Apply to Pages")
            option(.all, "All pages").frame(height: 22).padding(.leading, 7)
            if !request.selected.isEmpty {
                option(.selected, request.selected.count == 1 ? "Selected page" : "Selected pages")
                    .frame(height: 22).padding(.leading, 7)
            }
            HStack(spacing: 7) {
                option(.range, "From:")
                pageNumber("From:", text: $first)
                Text("To:")
                pageNumber("To:", text: $last)
            }
            .padding(.leading, 7)
            if scope == .range && interval == nil {
                Text("Enter a valid page range.").font(.caption).foregroundStyle(.red)
            }
            HStack(spacing: 8) {
                Spacer()
                Button { dismiss() } label: { Text("Cancel").frame(minWidth: 64) }
                    .keyboardShortcut(.cancelAction)
                Button(action: submit) { Text("Apply").frame(minWidth: 64) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(millimeters == nil || (scope == .range && interval == nil))
            }
            .controlSize(.large)
            .padding(.top, 4)
        }
        .font(.system(size: 13))
        .frame(width: 222)
        .padding(.top, 12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Page Resize").font(.headline).padding(.leading, 14).frame(height: 44)
            Divider()
            HStack(alignment: .top, spacing: 10) {
                preview
                controls
            }
            .padding(.top, 8).padding(.trailing, 16).padding(.bottom, 16)
        }
        .fixedSize()
    }
}

private struct GridThumbnailFrames: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// The grid lays out the new order immediately. Animate the remaining distance
// from the previous slot without moving the hit targets or the drag preview.
private struct GridPageSlide: ViewModifier, Animatable {
    let target: CGSize
    var animatableData: CGSize.AnimatableData

    init(_ target: CGSize) {
        self.target = target
        animatableData = target.animatableData
    }

    func body(content: Content) -> some View {
        var position = CGSize.zero
        position.animatableData = animatableData
        return content.offset(x: position.width - target.width, y: position.height - target.height)
    }
}

private struct GridRows {
    let columns: Int
    let columnStep: CGFloat
    let gap: CGFloat
    let heights: [CGFloat]

    // The thumbnail area excludes the captions below each row.
    func frames(for order: [Int]) -> [CGRect] {
        var result: [CGRect] = []
        var top: CGFloat = 0
        for start in stride(from: 0, to: order.count, by: columns) {
            let end = min(start + columns, order.count)
            let height = order[start..<end].reduce(CGFloat.zero) { max($0, heights[$1]) }
            result.append(CGRect(x: 0, y: top, width: columnStep, height: height))
            top += height + gap
        }
        return result
    }
}

private struct GridPageMove {
    let original: [String]
    let moving: [Int]
    let remaining: [Int]
    let frame: CGRect
    let source: Int
    let sourceInGroup: Int
    let preview: NSImage
    var location: CGPoint
    var translation: CGSize
    let rows: GridRows
    let originalRows: [CGRect]
    var rowFrames: [CGRect]
    let initialScroll: CGFloat
    var destination: Int?
    var order: [Int]

    func displacement(of index: Int, at slot: Int) -> CGSize {
        CGSize(width: CGFloat(slot % rows.columns - index % rows.columns) * rows.columnStep,
               height: rowFrames[slot / rows.columns].midY - originalRows[index / rows.columns].midY)
    }

    // Hit-test stationary slots, never the animated thumbnail under the pointer.
    mutating func updateTarget(scroll: CGFloat) {
        let columns = rows.columns
        let x = (location.x - frame.midX) / rows.columnStep
        let y = originalRows[source / columns].midY + location.y - frame.midY + scroll - initialScroll
        let row = originalRows.firstIndex { y <= $0.maxY + rows.gap / 2 } ?? originalRows.count - 1
        let column = min(columns - 1, max(0, source % columns + Int(x.rounded())))
        let target = min(original.count - 1, row * columns + column)
        guard target != (destination ?? source) else { return }
        destination = target
        order = remaining
        order.insert(contentsOf: moving, at: min(remaining.count, max(0, target - sourceInGroup)))
        rowFrames = rows.frames(for: order)
    }
}

private struct ReaderPDFGridShortcuts: NSViewRepresentable {
    enum Command { case selectAll, copy, paste, delete }
    let perform: (Command) -> Void

    func makeNSView(context: Context) -> Listener { Listener() }
    func updateNSView(_ view: Listener, context: Context) { view.performCommand = perform }

    final class Listener: NSView {
        var performCommand: ((Command) -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, !isHiddenOrHasHiddenAncestor,
                      window.attachedSheet == nil, !(window.firstResponder is NSText),
                      let performCommand else { return event }
                let command: Command
                if ReaderPDFDeleteShortcut.matches(event) {
                    command = .delete
                } else {
                    guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
                    else { return event }
                    switch event.charactersIgnoringModifiers?.lowercased() {
                    case "a": command = .selectAll
                    case "c": command = .copy
                    case "v": command = .paste
                    default: return event
                    }
                }
                if !event.isARepeat { performCommand(command) }
                return nil
            }
        }
    }
}
#endif

struct ReaderPDFPageOrganizer: View {
    let title: String
    let document: PDFDocument
    let pageIDs: [String]
    let currentID: String?
    let canEdit: Bool
    let canExport: Bool
    let canUndo: Bool
    let isWorking: Bool
    @Binding var selection: Set<String>
    let close: () -> Void
    let open: (String) -> Void
    let change: (ReaderPDFEditing.Change) -> Void
    let insert: (String) -> Void
    let paste: (String) -> Void
    let export: (Set<String>, ReaderPDFPageExportDestination) -> Void
    let undo: () -> Void

    var inSidebar = false
    #if os(macOS)
    var panelFocus: FocusState<Bool>.Binding?
    private var acceptsShortcuts: Bool { isActive && !isWorking && (!inSidebar || panelFocus?.wrappedValue == true) }

    func focusedPanel(_ focus: FocusState<Bool>.Binding) -> Self {
        var panel = self
        panel.panelFocus = focus
        return panel
    }

    @AppStorage("reader.pdf.gridShowsPageSize") private var showsPageSize = false
    @State private var resizeRequest: GridResizeRequest?
    @State private var selectionAnchor: String?
    @AppStorage("reader.pdf.pageGridToolbarPosition") private var toolbarPosition: ReaderPDFToolbarPosition = .top
    @Environment(\.readerTabIsActive) private var isActive
    @Environment(\.readerPDFSidebarInsets) private var sidebarInsets
    @State private var thumbnailFrames: [Int: CGRect] = [:]
    @State private var pageMove: GridPageMove?
    @GestureState private var dragging = false
    @State private var cancelledMove = false
    @State private var scrollPosition = ScrollPosition()
    @State private var scrollOffset: CGFloat = 0
    @State private var gridSpace = UUID()
    @State private var captionHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    @State private var hasClipboardPDF = false
    #if !os(macOS)
    @State private var isSelecting = false
    @State private var dragSession = UUID()
    @State private var dropTarget: String?
    #endif
    @Environment(\.displayScale) private var displayScale

    #if os(macOS)
    private func performGridCommand(_ command: ReaderPDFGridShortcuts.Command) {
        guard acceptsShortcuts else { return }
        switch command {
        case .selectAll:
            selection = Set(pageIDs)
        case .copy:
            if canExport, !selection.isEmpty { export(selection, .clipboard) }
        case .paste:
            // The paste handler reads the current PDF directly, even without a mouse move after Copy.
            if canEdit, !selection.isEmpty, let page = insertionPage { paste(page) }
        case .delete:
            if canEdit, !selection.isEmpty, selection.count < pageIDs.count { change(.delete(selection)) }
        }
    }

    // SwiftUI may invoke the underlying button when a context menu closes.
    private var isContextClick: Bool {
        guard let event = NSApp.currentEvent else { return false }
        return event.type == .rightMouseDown || event.type == .rightMouseUp
            || event.modifierFlags.contains(.control)
    }

    private func clickPage(_ id: String) {
        guard !isContextClick else { return }
        panelFocus?.wrappedValue = true
        let event = NSApp.currentEvent
        let mouse = event?.type == .leftMouseUp || event?.type == .leftMouseDown
        let flags = mouse ? event?.modifierFlags ?? [] : []
        let extend = flags.contains(.shift)
        let toggle = flags.contains(.command)
        if extend {
            if let anchor = selectionAnchor ?? currentID, let start = pageIDs.firstIndex(of: anchor),
               let end = pageIDs.firstIndex(of: id) {
                let range = pageIDs[min(start, end)...max(start, end)]
                if toggle { selection.formUnion(range) }
                else { selection = Set(range) }
                selectionAnchor = anchor
                return
            }
        }
        if toggle {
            selection.formSymmetricDifference([id])
        } else {
            selection = [id]
            if inSidebar { open(id) }
        }
        selectionAnchor = id
    }
    #endif

    private var actionPages: Set<String> {
        #if os(macOS)
        return selection
        #else
        if isSelecting { return selection.intersection(pageIDs) }
        guard let currentID, pageIDs.contains(currentID) else { return [] }
        return [currentID]
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            Group {
                if let panelFocus {
                    grid.focusable().focused(panelFocus).focusEffectDisabled()
                } else {
                    grid
                        .padding(toolbarPosition.edge, isActive ? ReaderPDFToolbarPosition.thickness : 0)
                        .overlay {
                            if isActive { actions }
                        }
                }
            }
            .background {
                if acceptsShortcuts {
                    ReaderPDFGridShortcuts(perform: performGridCommand)
                }
            }
            #else
            header
            actions
            Divider()
            grid
            #endif
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .sheet(item: $resizeRequest) { request in
            GridResizeSheet(request: request, pageIDs: pageIDs) { ids, size in
                guard canEdit, !isWorking else { return }
                change(.resize(ids, size))
            }
        }
        .onExitCommand {
            if dragging { cancelPageMove() }
        }
        .onChange(of: pageIDs) { cancelPageMove() }
        .onChange(of: isActive) { cancelPageMove() }
        .padding(.leading, inSidebar ? 0 : sidebarInsets.leading)
        .padding(.trailing, inSidebar ? 0 : sidebarInsets.trailing)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        #else
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        #endif
        .accessibilityIdentifier(inSidebar ? "ReaderPDFSidebarThumbnails" : "ReaderPDFPageOrganizer")
        .onAppear(perform: refreshClipboard)
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshClipboard() }
        .onContinuousHover { phase in
            if case .active = phase { refreshClipboard() }
        }
        #else
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in refreshClipboard() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshClipboard()
        }
        .accessibilityAction(.escape, close)
        #endif
    }

    #if !os(macOS)
    private var header: some View {
        let count = actionPages.count
        let selectedTitle = count == 1 ? String(appLocalized: "1 Page Selected") : String(appLocalized: "\(count) Pages Selected")
        return Text(isSelecting ? selectedTitle : title)
            .font(.headline)
            .lineLimit(1)
            .padding(.horizontal, 94)
            .frame(maxWidth: .infinity, minHeight: 57)
            .overlay(alignment: .leading) {
                Button("Close Pages", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .keyboardShortcut(.cancelAction)
            }
            .overlay(alignment: .trailing) {
                if isSelecting {
                    Button("Done") { isSelecting = false }
                        .buttonStyle(.borderedProminent)
                        .buttonBorderShape(.capsule)
                } else {
                    Button("Select") {
                        selection.removeAll()
                        isSelecting = true
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(!canEdit || pageIDs.isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .background(.bar)
    }

    @ViewBuilder
    private var selectAll: some View {
        if isSelecting {
            let ids = Set(pageIDs)
            let allSelected = !ids.isEmpty && ids.isSubset(of: selection)
            Button(allSelected ? "Deselect All" : "Select All",
                   systemImage: allSelected ? "square.on.square" : "checkmark.square") {
                selection = allSelected ? [] : ids
            }
            .labelStyle(.iconOnly)
            .help(allSelected ? "Deselect All" : "Select All")
            .disabled(ids.isEmpty || isWorking)
        }
    }

    #endif

    @ViewBuilder
    private var undoControl: some View {
        if isWorking {
            ProgressView().controlSize(.small)
                .frame(width: 44)
        } else {
            Button("Undo PDF Edit", systemImage: "arrow.uturn.backward", action: undo)
                .labelStyle(.iconOnly)
                .help("Undo PDF Edit")
                .disabled(!canUndo)
        }
    }

    private var insertionPage: String? {
        let pages = actionPages
        return pageIDs.last(where: pages.contains) ?? currentID
    }

    private var actions: some View {
        let pages = actionPages
        let insertionPage = self.insertionPage
        let cannotEdit = !canEdit || isWorking
        let cannotExport = !canExport || pages.isEmpty
        #if os(macOS)
        return ReaderPDFModeToolbar(position: $toolbarPosition) {
            EmptyView()
        } actions: { vertical in
            pageActions(pages, insertionPage: insertionPage, cannotEdit: cannotEdit,
                        cannotExport: cannotExport, vertical: vertical)
        }
        #else
        return HStack(spacing: 10) {
            selectAll
            ViewThatFits(in: .horizontal) {
                pageActions(pages, insertionPage: insertionPage, cannotEdit: cannotEdit, cannotExport: cannotExport)
                ScrollView(.horizontal) {
                    pageActions(pages, insertionPage: insertionPage, cannotEdit: cannotEdit, cannotExport: cannotExport)
                }
                .scrollIndicators(.hidden)
            }
            .frame(maxWidth: .infinity)
            undoControl
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        #endif
    }

    private func pageActions(_ pages: Set<String>, insertionPage: String?, cannotEdit: Bool,
                             cannotExport: Bool, vertical: Bool = false) -> some View {
        #if os(macOS)
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        #else
        let layout = AnyLayout(HStackLayout(spacing: 18))
        #endif
        return layout {
            #if os(macOS)
            insertionActions(after: insertionPage ?? pageIDs.last, cannotEdit: cannotEdit)
            #else
            Menu("Insert", systemImage: "plus.rectangle.on.rectangle") {
                if let insertionPage {
                    Button("Blank Page", systemImage: "doc") { change(.blank(after: insertionPage)) }
                    Button("Pages from PDF", systemImage: "folder") { insert(insertionPage) }
                }
            }
            .disabled(cannotEdit || insertionPage == nil)
            #endif
            pageCommands(pages, insertionPage: insertionPage, cannotEdit: cannotEdit, cannotExport: cannotExport)
            #if os(macOS)
            undoControl.disabled(pages.isEmpty)
            #endif
        }
        .font(.subheadline)
        #if os(macOS)
        .buttonStyle(ReaderPDFToolbarButtonStyle(horizontalPadding: vertical ? 0 : 5))
        #else
        .labelStyle(.titleAndIcon)
        #endif
        .menuIndicator(.hidden)
        .fixedSize(horizontal: !vertical, vertical: vertical)
    }

    #if os(macOS)
    @ViewBuilder
    private func insertionActions(after insertionPage: String?, cannotEdit: Bool) -> some View {
        Button("Insert Page", systemImage: "plus.rectangle.on.rectangle") {
            if let insertionPage { change(.blank(after: insertionPage)) }
        }
        .help("Insert Page")
        .disabled(cannotEdit || insertionPage == nil)
        Button("Append File", systemImage: "doc.badge.plus") {
            if let lastPage = pageIDs.last { insert(lastPage) }
        }
        .help("Append File")
        .disabled(cannotEdit || pageIDs.isEmpty)
    }

    @ViewBuilder
    private func sizeCommands(for pages: Set<String>) -> some View {
        Button(showsPageSize ? "Hide Page Size" : "Show Page Size") { showsPageSize.toggle() }
        Button("Page Resize") {
            let index = pageIDs.firstIndex(where: pages.contains) ?? currentID.flatMap { pageIDs.firstIndex(of: $0) } ?? 0
            guard let page = document.page(at: index) else { return }
            resizeRequest = GridResizeRequest(selected: pages, size: GridPaper.dimensions(page))
        }
        .disabled(!canEdit || isWorking || pageIDs.isEmpty)
    }

    @ViewBuilder
    private func pageMenu(for id: String) -> some View {
        let pages = selection.contains(id) ? selection : [id]
        let anchor = pageIDs.last(where: pages.contains) ?? id
        let cannotEdit = !canEdit || isWorking
        sizeCommands(for: pages)
            .onAppear {
                panelFocus?.wrappedValue = true
                if !selection.contains(id) {
                    selection = [id]
                    selectionAnchor = id
                }
                refreshClipboard()
            }
        Divider()
        insertionActions(after: anchor, cannotEdit: cannotEdit)
        Divider()
        pageCommands(pages, insertionPage: anchor, cannotEdit: cannotEdit,
                     cannotExport: !canExport || isWorking, inMenu: true)
    }
    #endif

    @ViewBuilder
    private func pageCommands(_ pages: Set<String>, insertionPage: String?, cannotEdit: Bool,
                              cannotExport: Bool, inMenu: Bool = false) -> some View {
        Button("Rotate Left", systemImage: "rotate.left") { change(.rotate(pages, -90)) }
            .help("Rotate Left")
            .disabled(cannotEdit || pages.isEmpty)
        Button("Rotate Right", systemImage: "rotate.right") { change(.rotate(pages, 90)) }
            .help("Rotate Right")
            .disabled(cannotEdit || pages.isEmpty)
        if inMenu { Divider() }
        Button("Copy", systemImage: "doc.on.doc") { export(pages, .clipboard) }
            .help("Copy")
            .disabled(cannotExport)
        pasteButton(after: insertionPage, cannotEdit: cannotEdit)
            #if os(macOS)
            .disabled(pages.isEmpty)
            #endif
        Button("Extract", systemImage: "arrow.up.document") { export(pages, .file) }
            .help("Extract")
            .disabled(cannotExport)
        if inMenu { Divider() }
        Button("Delete", systemImage: "trash", role: .destructive) { change(.delete(pages)) }
            .help("Delete")
            .disabled(cannotEdit || pages.isEmpty || pages.count == pageIDs.count)
    }

    private func pasteButton(after insertionPage: String?, cannotEdit: Bool) -> some View {
        Button("Paste", systemImage: "doc.on.clipboard") {
            if let insertionPage { paste(insertionPage) }
        }
        .help("Paste")
        .disabled(cannotEdit || insertionPage == nil || !hasClipboardPDF)
    }

    #if os(macOS)
    private func cancelPageMove() {
        cancelledMove = dragging
        pageMove = nil
    }

    private func rowHeight(at slot: Int, columns: Int, width: CGFloat) -> CGFloat {
        let start = slot / columns * columns
        return (start..<min(start + columns, pageIDs.count)).reduce(CGFloat.zero) { height, index in
            guard let page = document.page(at: index) else { return height }
            return max(height, GridPaper.thumbnailHeight(page, width: width))
        }
    }

    private func reorderGesture(in size: CGSize, columns: Int, width: CGFloat, spacing: CGFloat, rowSpacing: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(gridSpace))
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { value in
                guard !cancelledMove, isActive, canEdit, !isWorking, pageIDs.count > 1 else { return }
                if pageMove != nil {
                    pageMove?.location = value.location
                    pageMove?.translation = value.translation
                    pageMove?.updateTarget(scroll: scrollOffset)
                    return
                }
                guard let (index, frame) = thumbnailFrames.first(where: { $0.value.contains(value.startLocation) }),
                      pageIDs.indices.contains(index), let page = document.page(at: index) else { return }
                panelFocus?.wrappedValue = true
                let id = pageIDs[index]
                let selected: Set<String> = selection.contains(id) ? selection : [id]
                let moving = pageIDs.indices.filter { selected.contains(pageIDs[$0]) }
                let remaining = pageIDs.indices.filter { !selected.contains(pageIDs[$0]) }
                guard !remaining.isEmpty, let sourceInGroup = moving.firstIndex(of: index) else { return }
                let pixels = CGSize(width: frame.width * displayScale, height: frame.height * displayScale)
                let heights = pageIDs.indices.map { index in
                    document.page(at: index).map { GridPaper.thumbnailHeight($0, width: width) } ?? width
                }
                let rows = GridRows(columns: columns, columnStep: width + spacing,
                                    gap: 8 + captionHeight + rowSpacing, heights: heights)
                let order = remaining + moving
                pageMove = GridPageMove(original: pageIDs, moving: moving, remaining: remaining, frame: frame,
                                        source: index, sourceInGroup: sourceInGroup,
                                        preview: page.thumbnail(of: pixels, for: .cropBox),
                                        location: value.location, translation: value.translation,
                                        rows: rows, originalRows: rows.frames(for: Array(pageIDs.indices)),
                                        rowFrames: rows.frames(for: order), initialScroll: scrollOffset, order: order)
                pageMove?.updateTarget(scroll: scrollOffset)
            }
            .onEnded { value in
                defer { pageMove = nil }
                guard canEdit, !isWorking, let move = pageMove, move.original == pageIDs,
                      CGRect(origin: .zero, size: size).contains(value.location),
                      let destination = move.destination, destination != move.source else { return }
                let order = move.order.map { pageIDs[$0] }
                if order != pageIDs { change(.reorder(order)) }
            }
    }

    @ViewBuilder
    private var dragOverlay: some View {
        if let move = pageMove {
            Image(nsImage: move.preview).resizable()
                .frame(width: move.frame.width, height: move.frame.height)
                .shadow(radius: 7, y: 3)
                .overlay(alignment: .topTrailing) {
                    if move.moving.count > 1 {
                        Text(verbatim: String(move.moving.count)).foregroundStyle(.white)
                            .padding(6).background(Color.accentColor, in: .capsule)
                    }
                }
                .opacity(0.85)
                .position(x: move.frame.midX + move.translation.width, y: move.frame.midY + move.translation.height)
        }
    }

    private func edgeScroll(in size: CGSize) -> Int {
        guard let point = pageMove?.location, CGRect(origin: .zero, size: size).contains(point) else { return 0 }
        return point.y < 36 ? -1 : point.y > size.height - 36 ? 1 : 0
    }
    #endif

    private var grid: some View {
        GeometryReader { geometry in
            #if os(macOS)
            let count = inSidebar ? 1 : 7
            let spacing: CGFloat = min(24, geometry.size.width / 64)
            let margin: CGFloat = inSidebar ? 27 : spacing
            let available = geometry.size.width - 2 * margin - CGFloat(count - 1) * spacing
            let width = max(1, available / CGFloat(count))
            let rowSpacing: CGFloat = inSidebar ? 16 : spacing
            let columns = Array(repeating: GridItem(.fixed(width), spacing: spacing, alignment: .bottom), count: count)
            #else
            let count = max(1, min(5, Int((geometry.size.width + 8) / 250)))
            let margin: CGFloat = geometry.size.width >= 700 ? 44 : 16
            let spacing: CGFloat = geometry.size.width >= 700 ? 38 : 14
            let width = max(1, (geometry.size.width - 2 * margin - CGFloat(count - 1) * spacing) / CGFloat(count))
            let rowSpacing: CGFloat = 24
            let columns = Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .bottom), count: count)
            #endif
            ScrollViewReader { proxy in
                ScrollView {
                    #if os(macOS)
                    let move = pageMove?.original == pageIDs ? pageMove : nil
                    let indices = move?.order ?? Array(pageIDs.indices)
                    #else
                    let indices = pageIDs.indices
                    #endif
                    LazyVGrid(columns: columns, spacing: rowSpacing) {
                        ForEach(indices.enumerated(), id: \.element) { slot, index in
                            if let page = document.page(at: index) {
                                #if os(macOS)
                                let shift = move?.displacement(of: index, at: slot) ?? .zero
                                let height = move?.rowFrames[slot / count].height ?? rowHeight(at: slot, columns: count, width: width)
                                #else
                                let height = width * 1.42
                                #endif
                                tile(page, id: pageIDs[index], index: index, width: width, rowHeight: height)
                                    .id(pageIDs[index])
                                    #if os(macOS)
                                    .modifier(GridPageSlide(shift))
                                    .animation(reduceMotion || move == nil ? nil : .smooth(duration: 0.22), value: shift)
                                    .opacity(move?.moving.contains(index) == true ? 0 : 1)
                                    #endif
                            }
                        }
                    }
                    .padding(.horizontal, margin)
                    .padding(.vertical, 8)
                    .padding(.bottom, 16)
                    #if os(macOS)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
                    .background {
                        Button {
                            guard !isContextClick else { return }
                            selection.removeAll()
                            selectionAnchor = nil
                        } label: {
                            Color.clear.contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Deselect All")
                        .contextMenu {
                            pasteButton(after: insertionPage, cannotEdit: selection.isEmpty || !canEdit || isWorking)
                                .onAppear(perform: refreshClipboard)
                            Divider()
                            sizeCommands(for: selection)
                        }
                    }
                    #endif
                }
                #if os(macOS)
                .coordinateSpace(name: gridSpace)
                .onPreferenceChange(GridThumbnailFrames.self) { frames in
                    if pageMove == nil { thumbnailFrames = frames }
                }
                .highPriorityGesture(reorderGesture(in: geometry.size, columns: count, width: width,
                                                     spacing: spacing, rowSpacing: rowSpacing))
                .onChange(of: geometry.size.width) { if dragging { cancelPageMove() } }
                .onChange(of: dragging) {
                    if !dragging { cancelPageMove() }
                }
                .overlay { dragOverlay.allowsHitTesting(false) }
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: CGFloat.self) { $0.visibleRect.minY } action: { _, y in
                    scrollOffset = y
                    pageMove?.updateTarget(scroll: y)
                }
                .task(id: edgeScroll(in: geometry.size)) {
                    let direction = edgeScroll(in: geometry.size)
                    guard direction != 0 else { return }
                    while !Task.isCancelled, pageMove != nil {
                        scrollPosition.scrollTo(y: max(0, scrollOffset + CGFloat(direction * 10)))
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                }
                #endif
                .task(id: inSidebar ? currentID : nil) {
                    guard let currentID else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    #if os(macOS)
                    if inSidebar {
                        // Trackpad scrolling can change the reading page without moving keyboard focus.
                        guard pageMove == nil, !dragging else { return }
                        selection = [currentID]
                        selectionAnchor = currentID
                    }
                    #endif
                    proxy.scrollTo(currentID, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func tile(_ page: PDFPage, id: String, index: Int, width: CGFloat, rowHeight: CGFloat) -> some View {
        #if os(macOS)
        let isSelected = selection.contains(id)
        let emphasized = isSelected
        #else
        let isSelected = isSelecting && selection.contains(id)
        let emphasized = isSelected || id == dropTarget || (!isSelecting && id == currentID)
        let draggedPages = isSelecting ? selection : []
        #endif
        #if os(macOS)
        let height = GridPaper.thumbnailHeight(page, width: width)
        #else
        let height = rowHeight
        #endif
        let thumbnail = ReaderPDFThumbnail(page: page, size: CGSize(width: width * displayScale, height: height * displayScale))
            .id(ObjectIdentifier(page))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(emphasized ? Color.accentColor : Color.secondary.opacity(0.24),
                                  lineWidth: emphasized ? 2 : 1)
            }
            #if !os(macOS)
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .padding(5)
                        .background(.regularMaterial, in: .circle)
                        .padding(8)
                }
            }
            #endif
        let number = Text(page.label ?? String(index + 1))
            .font(.caption.monospacedDigit())
            .foregroundStyle(emphasized ? Color.accentColor : Color.secondary)
        let button = Button {
            #if os(macOS)
            clickPage(id)
            #else
            if !isSelecting { open(id) }
            else if isSelected { selection.remove(id) }
            else { selection.insert(id) }
            #endif
        } label: {
            #if os(macOS)
            thumbnail.contentShape(.rect)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: GridThumbnailFrames.self, value: [index: geometry.frame(in: .named(gridSpace))])
                    }
                }
            #else
            VStack(spacing: 8) {
                thumbnail.frame(width: width, height: height)
                number
            }
            .contentShape(.rect)
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Page \(page.label ?? String(index + 1))")
        .accessibilityAddTraits(emphasized ? .isSelected : [])
        #if os(macOS)
        .contextMenu { pageMenu(for: id) }
        .disabled(isWorking)
        #else
        .disabled(isSelecting && isWorking)
        #endif

        #if os(macOS)
        VStack(spacing: 8) {
            button
                .frame(width: width, height: height)
                .frame(width: width, height: rowHeight, alignment: .center)
            Button { clickPage(id) } label: {
                VStack(spacing: 8) {
                    number
                    if showsPageSize {
                        Text(verbatim: GridPaper.label(page))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(emphasized ? Color.accentColor : Color.secondary)
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { captionHeight = $0 }
            .contextMenu { pageMenu(for: id) }
            .disabled(isWorking)
        }
        #else
        let interactivePage = Group {
            if canEdit, !isWorking, pageIDs.count > 1 {
                button
                    .draggable(ReaderPDFPageDrag(sidebar: dragSession, page: id, selection: draggedPages))
                    .dropDestination(for: ReaderPDFPageDrag.self) { items, _ in
                        dropTarget = nil
                        guard let item = items.first, item.sidebar == dragSession,
                              let order = ReaderPDFEditing.orderAfterDrop(in: pageIDs, dragged: item.page,
                                                                        selected: item.selection, onto: id) else { return false }
                        change(.reorder(order))
                        return true
                    } isTargeted: { targeted in
                        if targeted { dropTarget = id }
                        else if dropTarget == id { dropTarget = nil }
                    }
            } else {
                button
            }
        }

        interactivePage
        #endif
    }

    private func refreshClipboard() {
        #if os(macOS)
        hasClipboardPDF = NSPasteboard.general.availableType(from: [.pdf]) != nil
        #else
        hasClipboardPDF = UIPasteboard.general.contains(pasteboardTypes: [UTType.pdf.identifier])
        #endif
    }
}
