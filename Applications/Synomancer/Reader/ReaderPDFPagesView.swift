import CoreTransferable
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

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
    @State private var image: Image?

    var body: some View {
        Group {
            if let image { image.resizable().scaledToFit() }
            else { Color.secondary.opacity(0.12) }
        }
        .task {
            let thumbnail = page.thumbnail(of: CGSize(width: 176, height: 224), for: .cropBox)
            #if os(macOS)
            image = Image(nsImage: thumbnail)
            #else
            image = Image(uiImage: thumbnail)
            #endif
        }
    }
}
