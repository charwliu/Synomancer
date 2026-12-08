import SwiftUI

struct ReaderExcerptSaveRequest: Identifiable {
    let id = UUID()
    let draft: ReaderNoteExcerptDraft
    let account: UUID
    let theme: ReaderWebAppearance.Theme?
}

struct ReaderExcerptSaveView: View {
    let request: ReaderExcerptSaveRequest
    let drafts: ReaderNoteDrafts

    @Environment(\.dismiss) private var dismiss
    @State private var library: ReaderLibrary?
    @State private var notes: [ReaderPersonalNote] = []
    @State private var notebooks = [ReaderNotebook.defaultNotebook]
    @State private var notebookID = ReaderNotebook.defaultID
    @State private var existing = false
    @State private var selection: UUID?
    @State private var title = ""
    @State private var comment = ""
    @State private var quoteHeight: CGFloat = 36
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Add to Note", systemImage: "note.text").font(.headline)
            Text("\(request.draft.bookTitle) · \(request.draft.target.label)").foregroundStyle(.secondary)
            if !request.draft.quote.isEmpty {
                ScrollView {
                    Text(request.draft.quote).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { quoteHeight = $0 }
                }
                .frame(height: min(150, max(1, quoteHeight)))
            }
            Picker("Destination", selection: $existing) {
                Text("New Note").tag(false)
                Text("Existing Note").tag(true)
            }
            .pickerStyle(.segmented)
            if existing {
                ReaderNoteDestinationPicker(notes: notes, selection: $selection)
            } else {
                TextField("Note Title", text: $title).textFieldStyle(.roundedBorder)
                ReaderNotebookPicker(notebooks: notebooks, selection: $notebookID).disabled(saving)
            }
            TextField("Comment", text: $comment, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...6)
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                Button(existing ? "Append" : "Save") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(library == nil || saving || (existing && selection == nil))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(idealWidth: 510)
        .interactiveDismissDisabled(saving)
        .task {
            title = request.draft.bookTitle
            await load()
        }
    }

    private func load() async {
        do {
            let loaded = try await ReaderLibrary.shared.currentLibrary()
            try await loadShelf(from: loaded)
            library = loaded
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save() {
        guard let library, !saving, !existing || selection != nil else { return }
        let destination = existing ? selection : nil
        let notebookID = notebookID
        let comment = comment
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmedTitle.isEmpty ? String(localized: "Book Excerpt") : trimmedTitle
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                if let destination { try await drafts.flushBeforeAppend(to: destination) }
                guard request.account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                _ = try await library.saveExcerpt(request.draft, comment: comment, to: destination,
                                                  title: title, operation: request.id, notebookID: notebookID)
                guard request.account == ReaderCloudController.shared.libraryRevision else { return }
                drafts.didSaveNote()
                dismiss()
            } catch {
                self.error = error.localizedDescription
                if case ReaderNotebookError.unavailable = error { try? await loadShelf(from: library) }
            }
        }
    }

    private func loadShelf(from library: ReaderLibrary) async throws {
        let shelf = try await library.personalNoteShelf()
        guard request.account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        notes = shelf.notes
        notebooks = shelf.notebooks
        if !notebooks.contains(where: { $0.id == notebookID }) { notebookID = ReaderNotebook.defaultID }
    }
}

struct ReaderNoteDestinationPicker: View {
    let notes: [ReaderPersonalNote]
    @Binding var selection: UUID?
    @State private var query = ""

    private var matches: [ReaderPersonalNote] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return notes.filter {
            search.isEmpty || title(for: $0).localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Search Notes", text: $query).textFieldStyle(.roundedBorder)
            if matches.isEmpty {
                Text(notes.isEmpty ? "No Notes" : "No Matching Notes").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                List(matches) { note in
                    Button { selection = note.id } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(title(for: note))
                                if note.versions.count > 1 {
                                    Text("Multiple Versions").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text(note.current.modifiedAt, format: .dateTime.day().month().hour().minute())
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if selection == note.id { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(note.versions.count > 1)
                    .accessibilityAddTraits(selection == note.id ? .isSelected : [])
                }
                .listStyle(.plain)
                .frame(minHeight: 100, idealHeight: 144, maxHeight: 180)
            }
        }
    }

    private func title(for note: ReaderPersonalNote) -> String {
        note.current.title.isEmpty ? String(localized: "Untitled Note") : note.current.title
    }
}
