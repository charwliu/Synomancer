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

#if os(macOS)
struct ReaderPDFSidebarThumbnails: View {
    let document: PDFDocument
    let pageIDs: [String]
    let currentID: String?
    let open: (String) -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width - 54)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 20) {
                        ForEach(Array(pageIDs.enumerated()), id: \.element) { index, id in
                            if let page = document.page(at: index) {
                                tile(page, index: index, id: id, width: width).id(id)
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
                .task(id: currentID) {
                    guard let currentID else { return }
                    await Task.yield()
                    proxy.scrollTo(currentID, anchor: .center)
                }
            }
        }
        .accessibilityIdentifier("ReaderPDFSidebarThumbnails")
    }

    private func tile(_ page: PDFPage, index: Int, id: String, width: CGFloat) -> some View {
        let size = page.bounds(for: .cropBox).size
        let upright = page.rotation.isMultiple(of: 180)
        let aspect = max(1, upright ? size.width : size.height) / max(1, upright ? size.height : size.width)
        let height = min(width * 2, width / aspect)
        let label = page.label ?? String(index + 1)
        return Button { open(id) } label: {
            VStack(spacing: 8) {
                ReaderPDFThumbnail(page: page, size: CGSize(width: width * displayScale, height: height * displayScale))
                    .id(ObjectIdentifier(page))
                    .frame(width: width, height: height)
                    .overlay {
                        RoundedRectangle(cornerRadius: 3)
                            .strokeBorder(id == currentID ? Color.accentColor : .clear, lineWidth: 2)
                    }
                Text(label).font(.caption.monospacedDigit().weight(id == currentID ? .semibold : .regular))
            }
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open page \(label)")
        .accessibilityAddTraits(id == currentID ? .isSelected : [])
    }
}
#endif

private struct ReaderPDFThumbnail: View {
    let page: PDFPage
    var size = CGSize(width: 176, height: 224)
    @State private var image: Image?

    var body: some View {
        Group {
            if let image { image.resizable().scaledToFit() }
            else { Color.secondary.opacity(0.12) }
        }
        .task {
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
    case file, clipboard, share
}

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

    private enum Filter { case all, annotated }

    @State private var filter = Filter.all
    @State private var isSelecting = false
    @State private var hasClipboardPDF = false
    @State private var dragSession = UUID()
    @State private var dropTarget: String?
    @Environment(\.displayScale) private var displayScale

    private var visiblePages: [Int] {
        if filter == .all { return Array(pageIDs.indices) }
        return pageIDs.indices.filter { index in
            document.page(at: index)?.annotations.contains { annotation in
                guard annotation.shouldDisplay, let type = annotation.type?.lowercased() else { return false }
                return type != "link" && type != "widget"
            } == true
        }
    }

    private var actionPages: Set<String> {
        if isSelecting { return selection.intersection(visiblePages.map { pageIDs[$0] }) }
        guard let currentID, let index = pageIDs.firstIndex(of: currentID),
              filter == .all || visiblePages.contains(index) else { return [] }
        return [currentID]
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            actions
            Divider()
            Picker("Pages to Show", selection: $filter) {
                Text("All Pages").tag(Filter.all)
                Text("Annotated").tag(Filter.annotated)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 275)
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            grid
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        #else
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        #endif
        .accessibilityIdentifier("ReaderPDFPageOrganizer")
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
        #endif
        .onChange(of: filter) { selection.removeAll() }
        .accessibilityAction(.escape, close)
    }

    private var header: some View {
        let count = actionPages.count
        let selectedTitle = count == 1 ? String(localized: "1 Page Selected") : String(localized: "\(count) Pages Selected")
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
                    .disabled(!canEdit || visiblePages.isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .background(.bar)
    }

    private var actions: some View {
        let pages = actionPages
        let insertionPage = pageIDs.last(where: pages.contains) ?? currentID
        let cannotEdit = !canEdit || isWorking
        let cannotExport = !canExport || pages.isEmpty
        return HStack(spacing: 10) {
            if isSelecting {
                let ids = Set(visiblePages.map { pageIDs[$0] })
                let allSelected = !ids.isEmpty && ids.isSubset(of: selection)
                Button(allSelected ? "Deselect All" : "Select All",
                       systemImage: allSelected ? "square.on.square" : "checkmark.square") {
                    selection = allSelected ? [] : ids
                }
                .labelStyle(.iconOnly)
                .disabled(ids.isEmpty || isWorking)
            }
            ViewThatFits(in: .horizontal) {
                pageActions(pages, insertionPage: insertionPage, cannotEdit: cannotEdit, cannotExport: cannotExport)
                ScrollView(.horizontal) {
                    pageActions(pages, insertionPage: insertionPage, cannotEdit: cannotEdit, cannotExport: cannotExport)
                }
                .scrollIndicators(.hidden)
            }
            .frame(maxWidth: .infinity)
            if isWorking {
                ProgressView().controlSize(.small)
                    .frame(width: 44)
            } else {
                Button("Undo PDF Edit", systemImage: "arrow.uturn.backward", action: undo)
                    .labelStyle(.iconOnly)
                    .disabled(!canUndo)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
        #if os(macOS)
        .background(.bar)
        #else
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        #endif
    }

    private func pageActions(_ pages: Set<String>, insertionPage: String?, cannotEdit: Bool,
                             cannotExport: Bool) -> some View {
        HStack(spacing: 18) {
            #if os(macOS)
            Button("Insert Page", systemImage: "plus.rectangle.on.rectangle") {
                if let insertionPage { change(.blank(after: insertionPage)) }
            }
            .disabled(cannotEdit || insertionPage == nil)
            Button("Append File", systemImage: "doc.badge.plus") {
                if let lastPage = pageIDs.last { insert(lastPage) }
            }
            .disabled(cannotEdit || pageIDs.isEmpty)
            #else
            Menu("Insert", systemImage: "plus.rectangle.on.rectangle") {
                if let insertionPage {
                    Button("Blank Page", systemImage: "doc") { change(.blank(after: insertionPage)) }
                    Button("Pages from PDF", systemImage: "folder") { insert(insertionPage) }
                }
            }
            .disabled(cannotEdit || insertionPage == nil)
            #endif
            Menu("Rotate", systemImage: "rotate.right") {
                Button("Rotate Left", systemImage: "rotate.left") { change(.rotate(pages, -90)) }
                Button("Rotate Right", systemImage: "rotate.right") { change(.rotate(pages, 90)) }
            }
            .disabled(cannotEdit || pages.isEmpty)
            Button("Copy", systemImage: "doc.on.doc") { export(pages, .clipboard) }
                .disabled(cannotExport)
            Button("Paste", systemImage: "doc.on.clipboard") {
                if let insertionPage { paste(insertionPage) }
            }
            .disabled(cannotEdit || insertionPage == nil || !hasClipboardPDF)
            Button("Extract", systemImage: "arrow.up.document") { export(pages, .file) }
                .disabled(cannotExport)
            Button("Delete", systemImage: "trash", role: .destructive) { change(.delete(pages)) }
                .disabled(cannotEdit || pages.isEmpty || pages.count == pageIDs.count)
            Button("Share", systemImage: "square.and.arrow.up") { export(pages, .share) }
                .disabled(cannotExport)
        }
        .font(.subheadline)
        .labelStyle(.titleAndIcon)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var grid: some View {
        let pages = visiblePages
        return GeometryReader { geometry in
            let count = max(1, min(5, Int((geometry.size.width + 8) / 250)))
            let margin: CGFloat = geometry.size.width >= 700 ? 44 : 16
            let spacing: CGFloat = geometry.size.width >= 700 ? 38 : 14
            let width = max(1, (geometry.size.width - 2 * margin - CGFloat(count - 1) * spacing) / CGFloat(count))
            let columns = Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .bottom), count: count)
            if pages.isEmpty {
                ContentUnavailableView("No Annotated Pages", systemImage: "highlighter")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 24) {
                            ForEach(pages, id: \.self) { index in
                                if let page = document.page(at: index) {
                                    tile(page, id: pageIDs[index], index: index, width: width)
                                        .id(pageIDs[index])
                                }
                            }
                        }
                        .padding(.horizontal, margin)
                        .padding(.vertical, 8)
                        .padding(.bottom, 16)
                    }
                    .task {
                        if filter == .all, let currentID {
                            await Task.yield()
                            proxy.scrollTo(currentID, anchor: .center)
                        }
                    }
                    .onChange(of: filter) {
                        if let first = visiblePages.first { proxy.scrollTo(pageIDs[first], anchor: .top) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tile(_ page: PDFPage, id: String, index: Int, width: CGFloat) -> some View {
        let isSelected = isSelecting && selection.contains(id)
        let emphasized = isSelected || id == dropTarget || (!isSelecting && id == currentID)
        let height = width * 1.42
        let button = Button {
            if !isSelecting { open(id) }
            else if isSelected { selection.remove(id) }
            else { selection.insert(id) }
        } label: {
            VStack(spacing: 8) {
                ReaderPDFThumbnail(page: page, size: CGSize(width: width * displayScale, height: height * displayScale))
                    .id(ObjectIdentifier(page))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(emphasized ? Color.accentColor : Color.secondary.opacity(0.24),
                                          lineWidth: emphasized ? 2 : 1)
                    }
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
                    .frame(width: width, height: height)
                Text(page.label ?? String(index + 1))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(emphasized ? Color.accentColor : Color.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Page \(page.label ?? String(index + 1))")
        .accessibilityAddTraits(emphasized ? .isSelected : [])
        .disabled(isSelecting && isWorking)

        if canEdit, !isWorking, filter == .all, pageIDs.count > 1 {
            button
                .draggable(ReaderPDFPageDrag(sidebar: dragSession, page: id, selection: isSelecting ? selection : []))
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

    private func refreshClipboard() {
        #if os(macOS)
        hasClipboardPDF = NSPasteboard.general.availableType(from: [.pdf]) != nil
        #else
        hasClipboardPDF = UIPasteboard.general.contains(pasteboardTypes: [UTType.pdf.identifier])
        #endif
    }
}

final class ReaderPDFPageShare: Identifiable {
    let url: URL

    init(data: Data, title: String) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let basename = String(title.prefix(100)).replacingOccurrences(of: "/", with: "–")
        url = directory.appending(path: String(localized: "\(basename) - Selected Pages.pdf"))
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

#if os(macOS)
struct ReaderPDFPageShareSheet: View {
    let pages: ReaderPDFPageShare
    let completed: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text(pages.url.lastPathComponent).font(.headline)
            HStack {
                Button("Done", action: completed).keyboardShortcut(.cancelAction)
                ShareLink(item: pages.url)
            }
        }
        .padding(24)
    }
}
#elseif os(iOS)
struct ReaderPDFPageShareSheet: UIViewControllerRepresentable {
    let pages: ReaderPDFPageShare
    let completed: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [pages.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { [pages] _, _, _, _ in
            withExtendedLifetime(pages) { Task { @MainActor in completed() } }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
