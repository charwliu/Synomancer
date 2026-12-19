import SwiftUI

struct ReaderRecoveredNotesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var cloud = ReaderCloudController.shared
    @State private var library: ReaderLibrary?
    @State private var revision: UUID?
    @State private var notes: [ReaderRecoveredNote] = []
    @State private var books: [String: ReaderBookGeneration] = [:]
    @State private var restoring = false
    @State private var exporting = false
    @State private var export: ReaderMarkdownNotes?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if library == nil && error == nil {
                    ProgressView()
                } else if notes.isEmpty {
                    ContentUnavailableView("No Recovered Notes", systemImage: "note.text")
                } else {
                    List(notes) { note in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(note.bookTitle).font(.headline)
                            if let reference = note.reference { Text(reference).foregroundStyle(.secondary) }
                            if let quote = note.quote, !quote.isEmpty { Text(quote).italic() }
                            if let text = note.note, !text.isEmpty { Text(text) }
                            if let book = books[note.scope.bookID], book.number > note.scope.number {
                                Button("Restore Note") { restore(note, to: book) }
                                    .buttonStyle(.borderless)
                                    .disabled(restoring)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            .navigationTitle("Recovered Notes")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem {
                    Button("Export Notes", systemImage: "square.and.arrow.up", action: prepareExport)
                        .disabled(notes.isEmpty)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 350)
        .task {
            let expected = cloud.libraryRevision
            do {
                let source = try await ReaderLibrary.shared.currentLibrary()
                guard expected == cloud.libraryRevision else { return }
                revision = expected
                library = source
                try await refresh(source)
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: cloud.libraryRevision) { _, _ in dismiss() }
        .fileExporter(isPresented: $exporting, document: export, contentType: ReaderMarkdownNotes.contentType,
                      defaultFilename: String(appLocalized: "Recovered Notes.md")) { result in
            export = nil
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .alert("Recovered Notes", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func refresh(_ source: ReaderLibrary) async throws {
        let recovered = try await source.recoveredNotes()
        let snapshot = try await source.snapshot()
        guard revision == cloud.libraryRevision else { return }
        notes = recovered
        books = Dictionary(uniqueKeysWithValues: snapshot.books.filter { $0.removedAt == nil }.map {
            ($0.id, $0.generation)
        })
    }

    private func restore(_ note: ReaderRecoveredNote, to generation: ReaderBookGeneration) {
        guard let library, revision == cloud.libraryRevision else { return }
        restoring = true
        Task {
            defer { restoring = false }
            do {
                try await library.restoreRecoveredNote(note, into: generation)
                if revision == cloud.libraryRevision {
                    NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                    cloud.requestSync()
                    try await refresh(library)
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func prepareExport() {
        export = ReaderMarkdownNotes(title: String(appLocalized: "Recovered Notes"), entries: notes.map { note in
            let reference = [note.bookTitle, note.reference].compactMap { $0 }.joined(separator: " · ")
            return .init(reference: reference, quote: note.quote, note: note.note)
        })
        exporting = true
    }
}
