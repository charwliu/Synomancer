import SwiftUI
import UniformTypeIdentifiers

struct ReaderBookFolderView: View {
    let library: ReaderLibrary
    let query: String
    let formatFilter: String
    let open: (ReaderBook) -> Void

    @State private var listing: ReaderBookFolder.Listing?
    @State private var choosingFolder = false
    @State private var work: Task<Void, Never>?
    @State private var opening: String?
    @State private var error: String?

    private var entries: [ReaderBookFolder.Entry] {
        (listing?.entries ?? []).filter {
            (query.isEmpty || $0.relativePath.localizedStandardContains(query)) &&
                (formatFilter.isEmpty || $0.format.rawValue == formatFilter)
        }
    }

    var body: some View {
        Group {
            if let listing {
                VStack(spacing: 0) {
                    HStack {
                        Label(listing.name, systemImage: "folder")
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Button("Refresh Books", systemImage: "arrow.clockwise") { run { try await refresh() } }
                            .labelStyle(.iconOnly)
                            .help("Refresh Books")
                        Menu("Book Folder", systemImage: "ellipsis.circle") {
                            Button("Choose Another Folder", systemImage: "folder") { choosingFolder = true }
                            Button("Disconnect Folder", systemImage: "link.badge.minus") {
                                run {
                                    try await library.unlinkBookFolder()
                                    try await refresh()
                                }
                            }
                        }
                        .labelStyle(.iconOnly)
                    }
                    .padding()
                    .disabled(work != nil)
                    if entries.isEmpty {
                        ContentUnavailableView(query.isEmpty && formatFilter.isEmpty ? "No Books in This Folder" : "No Matching Books",
                                               systemImage: "books.vertical")
                    } else {
                        List(entries) { entry in
                            Button {
                                run {
                                    opening = entry.id
                                    defer { opening = nil }
                                    let book = try await library.openBookFolderEntry(entry)
                                    try Task.checkCancellation()
                                    open(book)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: entry.format == .pdf ? "doc.richtext" : "book.closed")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.title).lineLimit(2)
                                        if !entry.parent.isEmpty {
                                            Text(entry.parent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if opening == entry.id {
                                        ProgressView().controlSize(.small).accessibilityLabel("Opening book")
                                    } else {
                                        Text(entry.format.rawValue.uppercased()).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .disabled(work != nil)
                        }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Book Folder", systemImage: "folder")
                } description: {
                    Text("Choose a folder in iCloud Drive to read its books in place.")
                } actions: {
                    Button("Choose Folder") { choosingFolder = true }.disabled(work != nil)
                }
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let access = ReaderImportSource(try result.get())
                run {
                    defer { withExtendedLifetime(access) {} }
                    try await library.linkBookFolder(access.url)
                    try await refresh()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
        .onAppear { run { try await refresh() } }
        .onDisappear { work?.cancel() }
        .alert("Book Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func refresh() async throws {
        let updated = try await library.bookFolderListing()
        try Task.checkCancellation()
        listing = updated
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
