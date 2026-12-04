import SwiftUI

struct ReaderExcerptSaveRequest: Identifiable {
    let id = UUID()
    let draft: ReaderNoteExcerptDraft
    let account: UUID
}

struct ReaderExcerptSaveView: View {
    let request: ReaderExcerptSaveRequest
    let drafts: ReaderNoteDrafts

    @Environment(\.dismiss) private var dismiss
    @State private var library: ReaderLibrary?
    @State private var notes: [ReaderPersonalNote] = []
    @State private var existing = false
    @State private var selection: UUID?
    @State private var query = ""
    @State private var title = ""
    @State private var comment = ""
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Add to Note", systemImage: "note.text").font(.headline)
            Text("\(request.draft.bookTitle) · \(request.draft.target.label)").foregroundStyle(.secondary)
            if !request.draft.quote.isEmpty {
                ScrollView {
                    Text(request.draft.quote).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 35, maxHeight: 150)
            }
            Picker("Destination", selection: $existing) {
                Text("New Note").tag(false)
                Text("Existing Note").tag(true)
            }
            .pickerStyle(.segmented)
            if existing {
                TextField("Search Notes", text: $query).textFieldStyle(.roundedBorder)
                List {
                    ForEach(notes.filter { query.isEmpty || $0.current.title.localizedCaseInsensitiveContains(query) }) { note in
                        Button { selection = note.id } label: {
                            HStack {
                                Text(note.current.title.isEmpty ? String(localized: "Untitled Note") : note.current.title)
                                Spacer()
                                if selection == note.id { Image(systemName: "checkmark") }
                                else if note.versions.count > 1 { Text("Multiple Versions").font(.caption) }
                            }
                        }
                        .disabled(note.versions.count > 1)
                    }
                }
                .frame(minHeight: 120, maxHeight: 200)
            } else {
                TextField("Note Title", text: $title).textFieldStyle(.roundedBorder)
            }
            TextField("Comment", text: $comment, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                Button(existing ? "Append" : "Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(library == nil || saving || (existing && selection == nil))
            }
        }
        .padding(20)
        .frame(idealWidth: 510)
        .interactiveDismissDisabled(saving)
        .task { await load() }
    }

    private func load() async {
        title = request.draft.bookTitle
        do {
            let loaded = try await ReaderLibrary.shared.currentLibrary()
            let available = try await loaded.personalNotes()
            guard request.account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            library = loaded
            notes = available
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save() {
        guard let library, !saving, !existing || selection != nil else { return }
        let destination = existing ? selection : nil
        let comment = comment
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty ? String(localized: "Book Excerpt") : trimmedTitle
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                if let destination { try await drafts.flushForExcerpt(to: destination) }
                guard request.account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                _ = try await library.saveExcerpt(request.draft, comment: comment, to: destination,
                                                  title: title, operation: request.id)
                guard request.account == ReaderCloudController.shared.libraryRevision else { return }
                drafts.didSaveExcerpt()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
