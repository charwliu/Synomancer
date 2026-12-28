import PDFRenderer
import SwiftUI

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
    let jump: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private func choose(_ page: Int) {
        dismiss()
        jump(page)
    }

    var body: some View {
        let pages = revision.numbering.matches(query)
        VStack {
            HStack {
                TextField("Page number or printed label", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if pages.count == 1, let page = pages.first { choose(page) } }
                Button("Close") { dismiss() }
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
                                    .background(page == current ? Color.accentColor.opacity(0.2) : .clear,
                                                in: RoundedRectangle(cornerRadius: 6))
                                }.buttonStyle(.plain).id(page)
                            }
                        }
                    }
                    .onAppear { if query.isEmpty { scroll.scrollTo(current, anchor: .center) } }
                    .onChange(of: query) {
                        if let first = pages.first { scroll.scrollTo(query.isEmpty ? current : first, anchor: .center) }
                    }
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 600, minHeight: 360, idealHeight: 580)
        #endif
    }
}

private struct ViewerThumbnail: View {
    @Environment(\.viewerDrawingBackend) private var backend
    private struct Key: Equatable {
        let revision: UUID
        let backend: PDFDrawingBackend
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
        .task(id: Key(revision: revision.id, backend: backend, page: page, scale: scale)) {
            image = nil
            failed = false
            do {
                let size = revision.sizes[page - 1]
                let width = min(106, 140 * size.width / size.height) * scale
                try Task.checkCancellation()
                let rendered = try await revision.image(page, width: width, backend: backend)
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
