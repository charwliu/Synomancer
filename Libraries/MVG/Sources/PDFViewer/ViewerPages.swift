import PDFRenderer
import SwiftUI
import UniformTypeIdentifiers

struct ViewerNumbering: Sendable {
    let count: Int
    let labels: [String]

    func title(_ page: Int) -> String {
        let number = String(page)
        guard labels.indices.contains(page - 1) else { return number }
        let label = labels[page - 1]
        return label.isEmpty || label == number ? number : "\(label) · \(number)"
    }

    func matches(_ input: String) -> [Int] {
        let term = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return Array(1...count) }
        let physical = Int(term)
        return (1...count).filter { page in
            page == physical || (labels.indices.contains(page - 1) && labels[page - 1] == term)
        }
    }
}

struct ViewerPages: View {
    let revision: ViewerRevision
    let current: Int
    var embedded = false
    let jump: (Int) -> Void
    let organize: (PDFPageBatchOperation, Set<Int>) -> Void
    @State private var selecting = false
    @State private var selection = Set<Int>()
    @State private var destination = ""
    @State private var confirmDelete = false
    private enum ExportRequest: Equatable {
        case extract(Set<Int>)
        case split(before: Int)
    }
    @State private var preparing: ExportRequest?
    @State private var parts = [PDFCopy]()
    @State private var exportingParts = false
    @State private var exportCopy: PDFCopy?
    @State private var exporting = false
    @State private var exportError: String?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private func choose(_ page: Int) {
        if selecting {
            if !selection.insert(page).inserted { selection.remove(page) }
            return
        }
        if !embedded { dismiss() }
        jump(page)
    }

    private func apply(_ operation: PDFPageBatchOperation) {
        if !embedded { dismiss() }
        organize(operation, selection)
    }

    private var moveTarget: Int? {
        guard let start = Int(destination), start > 0, !selection.isEmpty,
              start <= revision.reader.count - selection.count + 1 else { return nil }
        if selection.min() == start, selection.max() == start + selection.count - 1 { return nil }
        return start
    }

    private var tools: some View {
        VStack {
            HStack {
                Text("Selected: \(selection.count)").monospacedDigit()
                Spacer()
                if preparing != nil { ProgressView().controlSize(.small) }
                Menu {
                    Button("Export selected pages…") { preparing = .extract(selection) }
                    if selection.count == 1, let page = selection.first, page > 1 {
                        Button("Split before page \(page)…") { preparing = .split(before: page) }
                    }
                    Button("Rotate clockwise") { apply(.rotateClockwise) }
                    Button("Rotate counterclockwise") { apply(.rotateCounterclockwise) }
                    Button("Delete selected pages", role: .destructive) { confirmDelete = true }
                        .disabled(selection.count >= revision.reader.count)
                } label: {
                    Label("Edit pages", systemImage: "ellipsis.circle")
                }
                .disabled(selection.isEmpty)
            }
            HStack {
                TextField("First page after move", text: $destination)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Button("Move") { if let moveTarget { apply(.move(to: moveTarget)) } }
                    .disabled(moveTarget == nil)
            }
            if !selection.isEmpty {
                Text("Start at page 1–\(revision.reader.count - selection.count + 1). Selected pages stay in order.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("Delete \(selection.count) pages?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete pages", role: .destructive) { apply(.delete) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Earlier content can remain in file history. Deleting pages does not securely erase them.")
        }
    }

    var body: some View {
        let pages = revision.numbering.matches(query)
        VStack {
            HStack {
                TextField("Page number or printed label", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if pages.count == 1, let page = pages.first { choose(page) } }
                if !embedded { Button("Close") { dismiss() } }
            }
            if revision.canEditPages {
                HStack {
                    Button(selecting ? "Cancel Selection" : "Select") {
                        selecting.toggle()
                        selection.removeAll()
                        destination = ""
                    }
                    Spacer()
                    if selecting {
                        Button("Select matches") { selection.formUnion(pages) }.disabled(pages.isEmpty)
                        Button("Clear") { selection.removeAll() }.disabled(selection.isEmpty)
                    }
                }
                if selecting { tools }
            }
            if pages.isEmpty {
                ContentUnavailableView("No matching pages", systemImage: "doc.text.magnifyingglass")
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 12)], spacing: 16) {
                            ForEach(pages, id: \.self) { page in
                                Button { choose(page) } label: {
                                    VStack {
                                        ViewerThumbnail(revision: revision, page: page)
                                            .frame(width: 106, height: 140)
                                        Text(verbatim: revision.numbering.title(page))
                                            .lineLimit(1).monospacedDigit()
                                    }
                                    .padding(4)
                                    .overlay(alignment: .topTrailing) {
                                        if selecting {
                                            Image(systemName: selection.contains(page) ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(Color.accentColor)
                                                .background(.background, in: Circle())
                                        }
                                    }
                                    .background((selecting ? selection.contains(page) : page == current) ? Color.accentColor.opacity(0.2) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.plain)
                                .accessibilityAddTraits(selecting && selection.contains(page) ? .isSelected : [])
                                .id(page)
                            }
                        }
                    }
                    .onAppear { if query.isEmpty { scroll.scrollTo(current, anchor: .center) } }
                    .onChange(of: current) { _, page in
                        if embedded && query.isEmpty && !selecting { scroll.scrollTo(page, anchor: .center) }
                    }
                    .onChange(of: query) {
                        if let first = pages.first { scroll.scrollTo(query.isEmpty ? current : first, anchor: .center) }
                    }
                }
            }
        }
        .padding()
        .disabled(preparing != nil || exporting || exportingParts)
        .task(id: preparing) {
            guard let request = preparing, let editor = revision.editor else { return }
            do {
                switch request {
                case .extract(let pages):
                    let bytes = try await editor.exportPages(pages, expected: revision.id)
                    try Task.checkCancellation()
                    exportCopy = PDFCopy(bytes)
                    exporting = true
                case .split(let page):
                    let output = try await editor.split(before: page, expected: revision.id)
                    try Task.checkCancellation()
                    parts = [PDFCopy(output.earlier, filename: "Pages 1-\(page - 1).pdf"),
                             PDFCopy(output.later, filename: "Pages \(page)-\(revision.reader.count).pdf")]
                    exportingParts = true
                }
            } catch {
                if !Task.isCancelled { exportError = String(describing: error) }
            }
            if !Task.isCancelled { preparing = nil }
        }
        .fileExporter(isPresented: $exporting, document: exportCopy, contentType: .pdf,
                      defaultFilename: "Pages") { result in
            exportCopy = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .fileExporter(isPresented: $exportingParts, documents: parts, contentType: .pdf) { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .onChange(of: exportingParts) { if !exportingParts { parts.removeAll() } }
        .onChange(of: exporting) { if !exporting { exportCopy = nil } }
        .alert("Page export failed", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK") { exportError = nil }
        } message: {
            Text(verbatim: exportError ?? "")
        }
        #if os(macOS)
        .frame(minWidth: embedded ? nil : 360, idealWidth: embedded ? nil : 600,
               minHeight: embedded ? nil : 360, idealHeight: embedded ? nil : 580)
        #endif
    }
}

struct ViewerThumbnail: View {
    private struct Key: Equatable {
        let revision: UUID
        let page: Int
        let scale: CGFloat
    }
    let revision: ViewerRevision
    let page: Int
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "doc.badge.ellipsis")
            } else {
                ProgressView()
            }
        }
        .task(id: Key(revision: revision.id, page: page, scale: scale)) {
            image = nil
            failed = false
            do {
                let size = revision.sizes[page - 1]
                let width = min(106, 140 * size.width / size.height) * scale
                try Task.checkCancellation()
                let rendered = try await revision.displayImage(page, width: width, displayScale: scale)
                try Task.checkCancellation()
                image = rendered
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onDisappear { image = nil }
    }
}

struct ViewerPaperRequest: Identifiable {
    let id: UUID
    let page: Int
    let count: Int
    let size: CGSize
}

struct ViewerPaperSheet: View {
    let request: ViewerPaperRequest
    let apply: ([Int], CGSize) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var width: String
    @State private var height: String
    @State private var all = false

    init(request: ViewerPaperRequest, apply: @escaping ([Int], CGSize) -> Void) {
        self.request = request
        self.apply = apply
        _width = State(initialValue: Double(request.size.width).formatted(.number.grouping(.never)))
        _height = State(initialValue: Double(request.size.height).formatted(.number.grouping(.never)))
    }

    private var size: CGSize? {
        guard let w = try? Double(width, format: .number.grouping(.never), lenient: false),
              let h = try? Double(height, format: .number.grouping(.never), lenient: false),
              (1...14400).contains(w), (1...14400).contains(h) else { return nil }
        return CGSize(width: w, height: h)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Pages", selection: $all) {
                    Text("Current page (\(request.page))").tag(false)
                    Text("All pages (\(request.count))").tag(true)
                }
                Section {
                    TextField("Width (pt)", text: $width)
                    TextField("Height (pt)", text: $height)
                    Button("Swap Width and Height") { (width, height) = (height, width) }
                } footer: {
                    Text("Enter 1–14,400 points per side. Content is centered and scaled proportionally.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Resize Pages")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Resize") {
                        guard let size else { return }
                        apply(all ? Array(1...request.count) : [request.page], size)
                        dismiss()
                    }.disabled(size == nil)
                }
            }
        }
        #if os(macOS)
        .frame(width: 410, height: 330)
        #endif
    }
}
