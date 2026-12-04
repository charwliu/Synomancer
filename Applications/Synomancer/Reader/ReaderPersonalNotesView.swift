import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct ReaderPersonalNotesView: View {
    private enum Scope: Hashable {
        case all, conflicts, privateNotes, notebook(UUID)

        var title: LocalizedStringKey {
            switch self {
            case .all: "All Notes"
            case .conflicts: "Multiple Versions"
            case .privateNotes: "Private Notes"
            case .notebook: "Notebook"
            }
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("reader.notes.sort") private var sort = ReaderNoteSort.modified
    @State private var scope: Scope? = .all
    @State private var compactColumn: NavigationSplitViewColumn = .content
    @State private var cloud = ReaderCloudController.shared
    @State private var library: ReaderLibrary?
    @State private var notes: [ReaderPersonalNote] = []
    @State private var notebooks = [ReaderNotebook.defaultNotebook]
    @State private var notebookRequest: ReaderNotebookEditor.Request?
    @State private var tags: [ReaderNoteTag] = []
    @State private var selectedTagID: UUID?
    @State private var tagRequest: ReaderNoteTagEditor.Request?
    @State private var selection: UUID?
    @State private var query = ""
    @State private var searchResults: SearchResults?
    @State private var searchFocus: ReaderCitedNote?
    @State private var savedSearchPassage: ReaderCitedNote?
    @State private var showsAI = false
    let drafts: ReaderNoteDrafts
    @Binding var requestedNote: UUID?
    let returnToLibrary: () -> Void
    @State private var error: String?
    @State private var creating = false
    @State private var pendingSync = false
    @State private var readRequest = UUID()

    private struct SearchRequest: Hashable {
        let query: String
        let revisions: Set<UUID>
    }

    private struct SearchResults {
        let request: SearchRequest
        var hits: [UUID: [ReaderNoteSearchHit]] = [:]
        var failure: String?
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            notesSidebar
                .navigationTitle("Notes")
                .navigationSplitViewColumnWidth(min: 150, ideal: 185, max: 265)
        } content: {
            noteList
                .navigationTitle(scopeTitle)
                .navigationSplitViewColumnWidth(min: 225, ideal: 285, max: 405)
        } detail: {
            if let selection {
                editor(for: selection)
            } else {
                ContentUnavailableView("Select a Note", systemImage: "note.text")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: scope) { _, _ in
            if let selection, !visibleNotes.contains(where: { $0.id == selection }) {
                changeSelection(nil)
            }
        }
        .onChange(of: selectedTagID) { _, _ in
            if let selection, !visibleNotes.contains(where: { $0.id == selection }) {
                changeSelection(nil)
            }
        }
        .onChange(of: requestedNote) { _, id in
            if let id { openRequestedNote(id) }
        }
        .sheet(item: $notebookRequest) { request in
            ReaderNotebookEditor(request: request, notebooks: notebooks, apply: updateNotebook)
        }
        .sheet(item: $tagRequest) { request in
            ReaderNoteTagEditor(request: request, apply: updateTag)
        }
        .sheet(item: $savedSearchPassage) { ReaderCitedNoteView(passage: $0) }
        .task { await openLibrary() }
        .task(id: cloud.progressRevision) { await refresh() }
        .task(id: searchRequest) { [request = searchRequest] in
            do {
                try await Task.sleep(for: .milliseconds(160))
                await search(request)
            } catch {}
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerLibraryChanged)) { _ in
            Task { await refresh() }
        }
        .alert("Notes Unavailable", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private struct NoteMonth: Identifiable {
        let id: Date
        let notes: [ReaderPersonalNote]
    }

    private func noteMonths(_ notes: [ReaderPersonalNote]) -> [NoteMonth] {
        let calendar = Calendar.current
        let groups = Dictionary(grouping: notes) { note in
            calendar.dateInterval(of: .month, for: note.current.modifiedAt)?.start ?? note.current.modifiedAt
        }
        return groups.keys.sorted(by: >).compactMap { month in
            groups[month].map { NoteMonth(id: month, notes: $0) }
        }
    }

    private var notesSidebar: some View {
        List(selection: $scope) {
            Button(action: returnToLibrary) {
                Label("Library", systemImage: "books.vertical")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ReturnToLibraryFromNotes")

            Section("Notes") {
                NavigationLink(value: Scope.all) {
                    Label(Scope.all.title, systemImage: "note.text")
                }
                NavigationLink(value: Scope.privateNotes) {
                    Label(Scope.privateNotes.title, systemImage: "lock")
                }
                NavigationLink(value: Scope.conflicts) {
                    Label(Scope.conflicts.title, systemImage: "exclamationmark.circle")
                }
            }
            Section {
                ForEach(notebooks) { notebook in
                    NavigationLink(value: Scope.notebook(notebook.id)) {
                        Label(notebook.name, systemImage: "folder")
                    }
                    .contextMenu {
                        if !notebook.isDefault {
                            Button("Rename Notebook") { notebookRequest = .init(kind: .rename(notebook)) }
                            Button("Delete Notebook", role: .destructive) { notebookRequest = .init(kind: .delete(notebook)) }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Notebooks")
                    Spacer()
                    Button("New Notebook", systemImage: "plus") { notebookRequest = .init(kind: .create) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(library == nil)
                }
            }
            Section {
                ForEach(tags) { tag in
                    Button {
                        selectedTagID = selectedTagID == tag.id ? nil : tag.id
                        compactColumn = .content
                    } label: {
                        Label(tag.name, systemImage: selectedTagID == tag.id ? "checkmark" : "tag")
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Edit Tag") { tagRequest = .init(tag: tag) }
                    }
                }
            } header: {
                HStack {
                    Text("Tags")
                    Spacer()
                    Button("New Tag", systemImage: "plus") { tagRequest = .init() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(library == nil)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            Button { createNote() } label: {
                Label("New Note", systemImage: "plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(library == nil || creating)
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .padding(10)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack {
                Text(syncStatus).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 4)
                if cloud.enabled {
                    Button { cloud.syncNow() } label: {
                        Label("Sync Now", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .disabled(cloud.isSyncing)
                }
            }
            .padding(10)
            .background(.bar)
        }
    }

    private var noteList: some View {
        let request = searchRequest
        let results = searchResults.flatMap { $0.request == request ? $0 : nil }
        let shown = sort.ordered(visibleNotes.filter { request == nil || results?.hits[$0.id] != nil })
        let pinned = shown.filter(\.isPinned)
        let unpinned = shown.filter { !$0.isPinned }
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                TextField("Search Notes", text: $query)
                    .textFieldStyle(.roundedBorder)
                Menu("Filter and Sort", systemImage: "line.3.horizontal.decrease") {
                    Picker("Sort Notes", selection: $sort) {
                        Text("Date Modified").tag(ReaderNoteSort.modified)
                        Text("Title").tag(ReaderNoteSort.title)
                    }
                    Picker("Filter by Tag", selection: $selectedTagID) {
                        Text("All Tags").tag(nil as UUID?)
                        ForEach(tags) { tag in Text(tag.name).tag(Optional(tag.id)) }
                    }
                }
                .labelStyle(.iconOnly)
                if horizontalSizeClass == .compact {
                    Button { createNote() } label: {
                        Label("New Note", systemImage: "square.and.pencil").labelStyle(.iconOnly)
                    }
                    .disabled(library == nil || creating)
                }
            }
            .padding(12)
            if let selectedTagID, let tag = tags.first(where: { $0.id == selectedTagID }) {
                HStack {
                    Label(tag.name, systemImage: "tag").lineLimit(1)
                    Button("Clear Tag Filter", systemImage: "xmark.circle.fill") { self.selectedTagID = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                    Spacer()
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
            Divider()
            if library == nil && error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let request, let failure = results?.failure {
                ContentUnavailableView {
                    Label("Could Not Search Notes", systemImage: "magnifyingglass")
                } description: {
                    Text(failure)
                } actions: {
                    Button("Retry") { Task { await search(request) } }
                }
            } else if request != nil && results == nil {
                ProgressView("Searching Notes").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if shown.isEmpty {
                if request != nil {
                    ContentUnavailableView.search(text: query)
                } else {
                    ContentUnavailableView(scope == .conflicts ? "No Conflicting Notes" : "No Notes",
                                           systemImage: "note.text")
                }
            } else {
                List(selection: Binding(get: { selection }, set: changeSelection)) {
                    if !pinned.isEmpty {
                        Section("Pinned Notes") { ForEach(pinned) { noteLinks($0, matches: results?.hits[$0.id]) } }
                    }
                    if sort == .modified {
                        ForEach(noteMonths(unpinned)) { month in
                            Section {
                                ForEach(month.notes) { noteLinks($0, matches: results?.hits[$0.id]) }
                            } header: {
                                HStack {
                                    Text(month.id, format: .dateTime.month(.wide).year())
                                    Spacer()
                                    Text(month.notes.count, format: .number)
                                }
                                .font(.caption.weight(.semibold))
                            }
                        }
                    } else {
                        ForEach(unpinned) { noteLinks($0, matches: results?.hits[$0.id]) }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private func noteLinks(_ note: ReaderPersonalNote, matches: [ReaderNoteSearchHit]?) -> some View {
        if let matches {
            ForEach(matches) { hit in
                Button { openSearchHit(hit, in: note) } label: {
                    noteRow(note, hit: hit)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { noteActions(note) }
            }
        } else {
            NavigationLink(value: note.id) { noteRow(note) }
                .contextMenu { noteActions(note) }
        }
    }

    @ViewBuilder
    private func noteActions(_ note: ReaderPersonalNote) -> some View {
        Button(note.isPinned ? "Unpin Note" : "Pin Note", systemImage: note.isPinned ? "pin.slash" : "pin") {
            editOrganization { try await $0.setNotePinned(note.id, pinned: !note.isPinned) }
        }
        Menu("Tags", systemImage: "tag") {
            ForEach(tags) { tag in
                let attached = note.tagIDs.contains(tag.id)
                Button {
                    editOrganization { try await $0.setNoteTag(tag.id, on: note.id, attached: !attached) }
                } label: {
                    Label(tag.name, systemImage: attached ? "checkmark" : "tag")
                }
            }
            Button("New Tag", systemImage: "plus") { tagRequest = .init(noteID: note.id) }
        }
        Menu("Move to Notebook", systemImage: "folder") {
            ForEach(notebooks) { notebook in
                Button {
                    editOrganization { try await $0.moveNote(note.id, to: notebook.id) }
                } label: {
                    Label(notebook.name, systemImage: note.notebookID == notebook.id ? "checkmark" : "folder")
                }
                .disabled(note.notebookID == notebook.id)
            }
        }
    }

    private func noteRow(_ note: ReaderPersonalNote, hit: ReaderNoteSearchHit? = nil) -> some View {
        let excerpt = note.current.markdown.prefix(240).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let tagNames = tags.filter { note.tagIDs.contains($0.id) }.map(\.name).joined(separator: " · ")
        let title = hit.map { $0.title.isEmpty ? String(localized: "Untitled Note") : $0.title } ?? note.displayTitle
        let summary = hit.map { $0.id.target == .title ? "" : $0.snippet } ?? excerpt
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline).lineLimit(2)
            if !summary.isEmpty {
                Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            HStack(spacing: 8) {
                Text(note.current.modifiedAt, format: .dateTime.month().day().hour().minute())
                if note.versions.count > 1 {
                    Label("Multiple Versions", systemImage: "exclamationmark.circle")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !tagNames.isEmpty {
                Label(tagNames, systemImage: "tag").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 5)
    }

    private var syncStatus: String {
        if !cloud.enabled { return String(localized: "iCloud Sync Off") }
        if cloud.isSyncing { return String(localized: "Syncing with iCloud…") }
        if let status = cloud.status { return status }
        if pendingSync { return String(localized: "Waiting to Sync") }
        return String(localized: "iCloud Sync On")
    }

    private var visibleNotes: [ReaderPersonalNote] {
        notes.filter { note in
            switch scope {
            case .privateNotes: guard note.current.isPrivate else { return false }
            case .conflicts: guard note.versions.count > 1, !note.current.isPrivate else { return false }
            case .all, nil: guard !note.current.isPrivate else { return false }
            case .notebook(let id): guard note.notebookID == id, !note.current.isPrivate else { return false }
            }
            return selectedTagID.map(note.tagIDs.contains) ?? true
        }
    }

    private var searchRequest: SearchRequest? {
        let normalized = ReaderSearchText.normalize(query)
        guard library != nil, !normalized.isEmpty else { return nil }
        return .init(query: normalized, revisions: Set(visibleNotes.flatMap { $0.versions.map(\.id) }))
    }

    private func search(_ request: SearchRequest?) async {
        guard let request, let library else {
            if !Task.isCancelled { searchResults = nil }
            return
        }
        let account = cloud.libraryRevision
        searchResults = nil
        do {
            let hits = try await library.searchPersonalNotes(request.query, visibleRevisions: request.revisions)
            guard !Task.isCancelled, account == cloud.libraryRevision, request == searchRequest else { return }
            searchResults = .init(request: request, hits: Dictionary(grouping: hits, by: \.noteID))
        } catch {
            guard !Task.isCancelled, account == cloud.libraryRevision, request == searchRequest else { return }
            searchResults = .init(request: request, failure: error.localizedDescription)
        }
    }

    private func openSearchHit(_ hit: ReaderNoteSearchHit, in note: ReaderPersonalNote) {
        guard let revision = note.versions.first(where: { $0.id == hit.id.revisionID }) else { return }
        changeSelection(note.id)
        guard let editing = drafts.editors[note.id] else { return }
        if let bytes = hit.sourceBytes(in: revision) {
            let passage = ReaderCitedNote(revision: revision, sourceBytes: bytes)
            if editing.hasEdits || editing.saving || passage.sourceRange.flatMap({
                ReaderMarkdownDocument(revision.markdown).visibleRange(overlapping: $0)
            }) == nil {
                savedSearchPassage = passage
            } else {
                editing.open(revision)
                searchFocus = passage
            }
        } else {
            editing.open(revision)
            searchFocus = nil
        }
        compactColumn = .detail
    }

    private var selectedNotebook: UUID? {
        if case .notebook(let id) = scope { return id }
        return nil
    }

    private var scopeTitle: String {
        if let selectedNotebook, let notebook = notebooks.first(where: { $0.id == selectedNotebook }) { return notebook.name }
        switch scope ?? .all {
        case .all: return String(localized: "All Notes")
        case .conflicts: return String(localized: "Multiple Versions")
        case .privateNotes: return String(localized: "Private Notes")
        case .notebook: return String(localized: "Notebook")
        }
    }

    private func updateNotebook(_ action: ReaderNotebookEditor.Action) async throws {
        guard let library else { throw ReaderNotebookError.unavailable }
        let account = cloud.libraryRevision
        var showNotebook: UUID?
        switch action {
        case .create(let name):
            let notebook = try await library.createNotebook(name)
            showNotebook = notebook.id
        case .rename(let id, let title):
            try await library.renameNotebook(id, title: title)
        case .delete(let id, let destination):
            try await library.deleteNotebook(id, movingNotesTo: destination)
            if selectedNotebook == id { showNotebook = destination }
        }
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        ReaderNoteEditing.didSave()
        await refresh()
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        if let showNotebook {
            query = ""
            scope = .notebook(showNotebook)
            compactColumn = .content
        }
    }

    private func updateTag(_ action: ReaderNoteTagEditor.Action) async throws {
        guard let library else { throw ReaderNoteTagError.unavailable }
        let account = cloud.libraryRevision
        switch action {
        case .create(let name, let noteID): _ = try await library.createNoteTag(name, attachingTo: noteID)
        case .rename(let id, let name): try await library.renameNoteTag(id, title: name)
        case .delete(let id): try await library.deleteNoteTag(id)
        }
        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        ReaderNoteEditing.didSave()
        await refresh()
    }

    private func editOrganization(_ change: @escaping @MainActor (ReaderLibrary) async throws -> Void) {
        guard let library else { return }
        let account = cloud.libraryRevision
        Task {
            do {
                try await change(library)
                guard account == cloud.libraryRevision else { return }
                ReaderNoteEditing.didSave()
                await refresh()
                if let selection, !visibleNotes.contains(where: { $0.id == selection }) { changeSelection(nil) }
            } catch {
                if account == cloud.libraryRevision { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func editor(for id: UUID) -> some View {
        if let editing = drafts.editors[id], let note = notes.first(where: { $0.id == id }) {
            ReaderNoteEditor(showsAI: $showsAI, editing: editing, versions: note.versions, searchFocus: searchFocus)
            .id(id)
        } else {
            ContentUnavailableView("Select a Note", systemImage: "note.text")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func openLibrary() async {
        let account = cloud.libraryRevision
        do {
            let library = try await ReaderLibrary.shared.currentLibrary()
            guard !Task.isCancelled, account == cloud.libraryRevision else { return }
            self.library = library
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func refresh() async {
        guard let library else { return }
        let request = UUID()
        let account = cloud.libraryRevision
        readRequest = request
        do {
            let shelf = try await library.personalNoteShelf()
            let pending = try await library.hasPendingPersonalNoteChanges()
            guard !Task.isCancelled, request == readRequest, account == cloud.libraryRevision else { return }
            notes = shelf.notes
            notebooks = shelf.notebooks
            tags = shelf.tags
            if let selectedNotebook, !notebooks.contains(where: { $0.id == selectedNotebook }) { scope = .all }
            if let selectedTagID, !tags.contains(where: { $0.id == selectedTagID }) { self.selectedTagID = nil }
            pendingSync = pending
            for note in notes { drafts.editors[note.id]?.receive(note) }
            if let requestedNote { openRequestedNote(requestedNote) }
        } catch {
            guard request == readRequest, account == cloud.libraryRevision else { return }
            self.error = error.localizedDescription
        }
    }

    private func changeSelection(_ id: UUID?) {
        guard selection != id else { return }
        searchFocus = nil
        if let selection { drafts.editors[selection]?.flush() }
        if let id, drafts.editors[id] == nil {
            guard let library, let note = notes.first(where: { $0.id == id }) else { return }
            drafts.editors[id] = ReaderNoteEditing(note.current, library: library)
        }
        selection = id
    }

    private func openRequestedNote(_ id: UUID) {
        guard let note = notes.first(where: { $0.id == id }) else { return }
        query = ""
        if let selectedTagID, !note.tagIDs.contains(selectedTagID) { self.selectedTagID = nil }
        scope = note.current.isPrivate ? .privateNotes : .all
        changeSelection(id)
        compactColumn = .detail
        requestedNote = nil
    }

    private func createNote(title: String = "", source: Data = Data(), privateNote: Bool? = nil) {
        guard let library, !creating else { return }
        let isPrivate = privateNote ?? (scope == .privateNotes)
        let notebookID = selectedNotebook ?? ReaderNotebook.defaultID
        let tagID = selectedTagID
        let account = cloud.libraryRevision
        creating = true
        Task {
            defer { creating = false }
            do {
                let revision = try await library.savePersonalNote(noteID: UUID(), revisionID: UUID(), baseID: nil,
                                                                  title: title, source: source, privateNote: isPrivate,
                                                                  notebookID: notebookID, tagID: tagID)
                ReaderNoteEditing.didSave()
                guard account == cloud.libraryRevision else { return }
                let note = ReaderPersonalNote(id: revision.noteID, versions: [revision], notebookID: notebookID,
                                              tagIDs: Set(tagID.map { [$0] } ?? []))
                if !notes.contains(where: { $0.id == note.id }) { notes.insert(note, at: 0) }
                if isPrivate { scope = .privateNotes }
                else if selectedNotebook != notebookID { scope = .all }
                query = ""
                changeSelection(note.id)
                compactColumn = .detail
            } catch {
                guard account == cloud.libraryRevision else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

@MainActor
@Observable
final class ReaderNoteDrafts {
    fileprivate var editors: [UUID: ReaderNoteEditing] = [:]

    func flushBeforeAppend(to destination: UUID) async throws {
        if let editor = editors[destination] { _ = try await editor.savedVersionForAI() }
    }

    func didSaveNote() { ReaderNoteEditing.didSave() }
}

@MainActor
@Observable
fileprivate final class ReaderNoteEditing {
    private let library: ReaderLibrary
    private(set) var base: ReaderNoteRevision
    private(set) var title: String
    private(set) var markdown: String
    private(set) var failure: String?
    private(set) var saving = false
    private var debounce: Task<Void, Never>?
    private var writer: Task<Void, Never>?

    var hasEdits: Bool {
        !title.utf8.elementsEqual(base.title.utf8) || !base.source.elementsEqual(markdown.utf8)
    }

    init(_ revision: ReaderNoteRevision, library: ReaderLibrary) {
        self.library = library
        base = revision
        title = revision.title
        markdown = revision.markdown
    }

    func changeTitle(_ value: String) {
        title = value
        scheduleSave()
    }

    func changeMarkdown(_ value: String) {
        markdown = value
        scheduleSave()
    }

    private struct AppendFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    var aiAnswerBlocks: [ReaderAINoteAnswerBlock] {
        ReaderAINoteAnswerBlock.preserving(base.aiAnswerBlocks ?? [], from: base.source, in: Data(markdown.utf8))
    }

    var excerpts: [ReaderNoteExcerpt] {
        ReaderNoteExcerpt.preserving(base.excerpts ?? [], from: base.source, in: Data(markdown.utf8))
    }

    func appendAIAnswer(_ draft: ReaderAINoteDraft, operation: UUID) async throws {
        try await flushForSync()
        guard !saving, !hasEdits else { throw ReaderNoteError.versionsChanged }
        saving = true
        defer { saving = false }
        let result = try await library.appendAIAnswer(draft, to: base.noteID, baseID: base.id, operation: operation)
        if result.appended {
            base = result.revision
            title = result.revision.title
            markdown = result.revision.markdown
            Self.didSave()
        }
    }

    func flushForSync() async throws {
        flush()
        if let writer { await writer.value }
        if let failure { throw AppendFailure(message: failure) }
    }

    func savedVersionForAI() async throws -> ReaderNoteRevision {
        try await flushForSync()
        guard !hasEdits, !saving else { throw ReaderNoteError.versionsChanged }
        return base
    }

    private func scheduleSave() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            self?.flush()
        }
    }

    func flush(resolving expectedHeads: Set<UUID>? = nil) {
        debounce?.cancel()
        debounce = nil
        guard writer == nil, hasEdits || expectedHeads != nil else { return }
        saving = true
        failure = nil
        writer = Task {
            #if os(iOS)
            var assertion = UIBackgroundTaskIdentifier.invalid
            let endAssertion: @MainActor @Sendable () -> Void = {
                guard assertion != .invalid else { return }
                UIApplication.shared.endBackgroundTask(assertion)
                assertion = .invalid
            }
            assertion = UIApplication.shared.beginBackgroundTask(withName: "Save note", expirationHandler: endAssertion)
            #endif
            defer {
                #if os(iOS)
                endAssertion()
                #endif
                saving = false
                writer = nil
            }
            var resolution = expectedHeads
            repeat {
                let snapshotTitle = title
                let snapshotSource = Data(markdown.utf8)
                do {
                    base = try await library.savePersonalNote(noteID: base.noteID, revisionID: UUID(), baseID: base.id,
                                                              title: snapshotTitle, source: snapshotSource,
                                                              resolving: resolution)
                    resolution = nil
                    Self.didSave()
                } catch {
                    failure = error.localizedDescription
                    return
                }
            } while hasEdits
        }
    }

    func receive(_ note: ReaderPersonalNote) {
        guard !hasEdits, !saving, !note.versions.contains(where: { $0.id == base.id }) else { return }
        open(note.current)
    }

    func open(_ revision: ReaderNoteRevision) {
        guard !hasEdits, !saving else { return }
        base = revision
        title = revision.title
        markdown = revision.markdown
        failure = nil
    }

    static func didSave() {
        ReaderCloudController.shared.requestSync()
    }
}

private struct ReaderNoteEditor: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview = false
    @State private var exporting = false
    @State private var speechID = UUID()
    @Binding var showsAI: Bool
    @Environment(\.undoManager) private var undoManager
    @Environment(\.openReaderAINoteCitation) private var openCitation
    @Environment(\.openReaderSourceCitation) private var openSourceCitation
    @Environment(\.openReaderNotePassage) private var openNotePassage
    @State private var exportError: String?
    @State private var citationError: String?
    let editing: ReaderNoteEditing
    let versions: [ReaderNoteRevision]
    let searchFocus: ReaderCitedNote?

    private var searchPassage: ReaderCitedNote? {
        guard !editing.hasEdits, searchFocus?.revision.id == editing.base.id else { return nil }
        return searchFocus
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { editMode; Spacer(); actions }
                VStack(alignment: .leading) { editMode; actions }
            }
            .padding(12)
            .background(.bar)
            Divider()
            if versions.count > 1 { versionPicker }
            excerptSources
            aiSources
            VStack(alignment: .leading, spacing: 12) {
                TextField("Untitled Note", text: Binding(get: { editing.title }, set: editing.changeTitle))
                    .textFieldStyle(.plain)
                    .font(.largeTitle.weight(.semibold))
                    .accessibilityIdentifier("NoteTitle")
                if preview {
                    ReaderMarkdownPreview(markdown: editing.markdown, speechID: speechID,
                                          sourceFocus: searchPassage?.sourceRange)
                        .id(searchPassage?.id)
                } else {
                    TextEditor(text: Binding(get: { editing.markdown }, set: editing.changeMarkdown))
                        .font(.body.monospaced())
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Markdown Source")
                }
            }
            .frame(maxWidth: 760, maxHeight: .infinity, alignment: .topLeading)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let failure = editing.failure {
                    Text(failure).foregroundStyle(.red)
                    Button("Retry") { editing.flush() }
                } else {
                    Text(editing.saving || editing.hasEdits ? "Saving Locally…" : "Saved Locally")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .font(.caption)
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .alert("Could Not Open Citation", isPresented: Binding(
            get: { citationError != nil }, set: { if !$0 { citationError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(citationError ?? "")
        }
        .inspector(isPresented: $showsAI) {
            VStack(spacing: 0) {
                HStack {
                    Label("Note AI", systemImage: "sparkles").font(.headline)
                    Spacer()
                    Button("Close Note AI", systemImage: "xmark") { showsAI = false }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .padding(12)
                Divider()
                ReaderSourceAIPanel(
                    key: .note(editing.base.noteID),
                    source: .init(title: editing.title.isEmpty ? String(localized: "Untitled Note") : editing.title,
                                  noteMarkdown: editing.markdown),
                    readNote: { try await editing.savedVersionForAI() },
                    openCitation: { target in
                        guard let openNotePassage else { return false }
                        do {
                            try await openNotePassage(target)
                            return true
                        } catch {
                            if !Task.isCancelled { citationError = error.localizedDescription }
                            return false
                        }
                    },
                    appendToNote: { draft, operation in
                        try await editing.appendAIAnswer(draft, operation: operation)
                    }
                )
            }
            .inspectorColumnWidth(min: 250, ideal: 350, max: 540)
        }
        .fileExporter(isPresented: $exporting, document: ReaderPersonalMarkdownFile(source: Data(editing.markdown.utf8)),
                      contentType: ReaderPersonalMarkdownFile.contentType, defaultFilename: editing.title.isEmpty
                        ? String(localized: "Untitled Note") : editing.title) { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
        .alert("Could Not Export Note", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .onChange(of: searchFocus?.id, initial: true) { _, id in
            if id != nil { preview = true }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { editing.flush() }
        }
        .onDisappear {
            SpeechSynthesizer.shared.stopReading(for: speechID)
            editing.flush()
        }
    }

    @ViewBuilder
    private var excerptSources: some View {
        let excerpts = editing.excerpts
        if !excerpts.isEmpty {
            DisclosureGroup("Book Excerpts") {
                ForEach(excerpts) { excerpt in
                    Button {
                        Task {
                            do { try await openSourceCitation?(excerpt.draft.citation) }
                            catch { citationError = error.localizedDescription }
                        }
                    } label: {
                        Label("\(excerpt.draft.bookTitle) · \(excerpt.draft.target.label)", systemImage: "book")
                    }
                    .disabled(openSourceCitation == nil)
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var aiSources: some View {
        let blocks = editing.aiAnswerBlocks
        if !blocks.isEmpty {
            DisclosureGroup("AI Answers and Sources") {
                ForEach(blocks) { block in
                    Label("AI Answer", systemImage: "sparkles")
                    ForEach(uniqueSources(in: block)) { reference in
                        Button {
                            Task {
                                do { try await openCitation?(reference) }
                                catch { citationError = error.localizedDescription }
                            }
                        } label: {
                            Label("S\(reference.number) · \(reference.target.label)", systemImage: "text.quote")
                        }
                        .disabled(openCitation == nil)
                        .buttonStyle(.borderless)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }

    private func uniqueSources(in block: ReaderAINoteAnswerBlock) -> [ReaderAINoteReference] {
        var numbers: Set<Int> = []
        return block.references.filter { numbers.insert($0.number).inserted }
    }

    private var editMode: some View {
        Picker("Note View", selection: $preview) {
            Text("Markdown").tag(false)
            Text("Preview").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 235)
    }

    private var actions: some View {
        HStack {
            Button("Undo", systemImage: "arrow.uturn.backward") { undoManager?.undo() }
                .labelStyle(.iconOnly)
            Button("Redo", systemImage: "arrow.uturn.forward") { undoManager?.redo() }
                .labelStyle(.iconOnly)
            Button { editing.flush() } label: { Label("Save", systemImage: "checkmark") }
                .disabled(!editing.hasEdits || editing.saving)
                .keyboardShortcut("s", modifiers: .command)
            if !editing.base.isPrivate {
                Button { exporting = true } label: { Label("Export Markdown", systemImage: "square.and.arrow.up") }
                    .labelStyle(.iconOnly)
            }
            Button("AI", systemImage: "sparkles") { showsAI.toggle() }
                .accessibilityValue(showsAI ? "Shown" : "Hidden")
        }
    }

    private var versionPicker: some View {
        HStack {
            Menu("Multiple Versions") {
                ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                    Button {
                        editing.open(version)
                    } label: {
                        let symbol = version.id == editing.base.id ? "checkmark" : "doc.text"
                        if let count = version.aiAnswerBlocks?.count, count > 0 {
                            Label("Version \(index + 1) · AI answers: \(count)", systemImage: symbol)
                        } else {
                            Label("Version \(index + 1)", systemImage: symbol)
                        }
                    }
                }
            }
            .disabled(editing.hasEdits || editing.saving)
            Button("Use This Version") {
                editing.flush(resolving: Set(versions.map(\.id)))
            }
            .disabled(editing.saving || !versions.contains(where: { $0.id == editing.base.id }))
        }
        .padding([.horizontal, .bottom], 12)
    }
}

private struct ReaderPersonalMarkdownFile: FileDocument {
    static let contentType = UTType(filenameExtension: "md", conformingTo: .plainText) ?? .plainText
    static var readableContentTypes: [UTType] { [contentType] }
    let source: Data

    init(source: Data) { self.source = source }

    init(configuration: ReadConfiguration) throws {
        guard let source = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.source = source
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: source)
    }
}
