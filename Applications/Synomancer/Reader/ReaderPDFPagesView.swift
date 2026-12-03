import PDFKit
import SwiftUI

struct ReaderPDFPagesView: View {
    let document: PDFDocument
    let pageIDs: [String]
    let currentID: String?
    let canEdit: Bool
    let isSaving: Bool
    @Binding var selection: Set<String>
    var open: (String) -> Void
    var change: (ReaderPDFEditing.Change) -> Void
    var extract: (Set<String>) -> Void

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
                            .disabled(selection.isEmpty)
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
                                Button {
                                    open(id)
                                } label: {
                                    ReaderPDFThumbnail(page: page)
                                        .frame(width: 88, height: 112)
                                        .background(.background)
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 3)
                                                .stroke(id == currentID ? Color.accentColor : Color.secondary.opacity(0.3))
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open page \(index + 1)")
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
