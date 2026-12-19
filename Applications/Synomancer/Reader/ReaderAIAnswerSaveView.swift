import SwiftUI

extension EnvironmentValues {
    @Entry var readerAIAnswerNoteWriter: ReaderAIAnswerNoteWriter? = nil
}

@MainActor
final class ReaderAIAnswerNoteWriter {
    let account: UUID
    let drafts: ReaderNoteDrafts
    private let open: @MainActor (UUID) -> Void

    init(account: UUID, drafts: ReaderNoteDrafts, open: @escaping @MainActor (UUID) -> Void) {
        self.account = account
        self.drafts = drafts
        self.open = open
    }

    private func currentLibrary() async throws -> ReaderLibrary {
        guard account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        let library = try await ReaderLibrary.shared.currentLibrary()
        guard account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        return library
    }

    func openNote(_ id: UUID) {
        if account == ReaderCloudController.shared.libraryRevision { open(id) }
    }

    func shelf() async throws -> ReaderNoteShelf {
        let library = try await currentLibrary()
        let shelf = try await library.personalNoteShelf()
        guard account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        return shelf
    }

    func save(_ draft: ReaderAINoteDraft, title: String, notebookID: UUID, noteID: UUID, revisionID: UUID) async throws -> UUID {
        let library = try await currentLibrary()
        let bytes = draft.answer.source
        let block = draft.block(operation: noteID, noteBytes: 0..<bytes.count)
        _ = try await library.savePersonalNote(noteID: noteID, revisionID: revisionID, baseID: nil,
                                               title: title, source: bytes, aiAnswer: block, notebookID: notebookID)
        guard account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        drafts.didSaveNote()
        return noteID
    }

    func append(_ draft: ReaderAINoteDraft, to noteID: UUID, operation: UUID) async throws -> UUID {
        let library = try await currentLibrary()
        try await drafts.flushBeforeAppend(to: noteID)
        guard account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        _ = try await library.appendAIAnswer(draft, to: noteID, operation: operation)
        guard account == ReaderCloudController.shared.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
        drafts.didSaveNote()
        return noteID
    }
}

struct ReaderAIAnswerSaveView: View {
    enum Destination {
        case newNote
        case currentNote(String)
        case existingNote
    }

    enum Confirmation {
        case newNote(title: String, notebookID: UUID)
        case currentNote
        case existingNote(UUID)
    }

    enum TitleModel {
        case local(String)
        case external(ReaderAIExternalModel)
    }

    let answer: ReaderAIAnswer
    let references: [ReaderAICitationReview.Reference]
    let destination: Destination
    let titleModel: TitleModel?
    let operationID: UUID
    let writer: ReaderAIAnswerNoteWriter?
    let save: @MainActor (Confirmation, UUID) async throws -> UUID

    @Environment(\.dismiss) private var dismiss
    @State private var title: ReaderAIAnswerTitleDraft
    @State private var remoteRequest: UUID?
    @State private var saving = false
    @State private var failure: String?
    @State private var notes: [ReaderPersonalNote] = []
    @State private var notebooks = [ReaderNotebook.defaultNotebook]
    @State private var notebookID = ReaderNotebook.defaultID
    @State private var selectedNote: UUID?
    @State private var existingOperations: [UUID: UUID] = [:]
    @State private var loadingNotes = false
    @State private var savedNote: UUID?

    init(answer: ReaderAIAnswer, destination: Destination, references: [ReaderAICitationReview.Reference] = [],
         titleModel: TitleModel? = nil, operationID: UUID, writer: ReaderAIAnswerNoteWriter?,
         save: @escaping @MainActor (Confirmation, UUID) async throws -> UUID) {
        self.answer = answer
        self.references = references
        self.destination = destination
        self.titleModel = titleModel
        self.operationID = operationID
        self.writer = writer
        self.save = save
        _title = State(initialValue: ReaderAIAnswerTitleDraft(initialTitle: answer.suggestedTitle))
    }

    private var isNewNote: Bool {
        if case .newNote = destination { return true }
        return false
    }

    private var heading: LocalizedStringKey {
        switch destination {
        case .newNote: "Save as New Note"
        case .currentNote: "Append to This Note"
        case .existingNote: "Append to Existing Note"
        }
    }

    private var selectedTarget: ReaderPersonalNote? {
        notes.first { $0.id == selectedNote && $0.versions.count == 1 }
    }

    private var openFence: Int? {
        selectedTarget.flatMap { ReaderAIAnswer.unclosedCodeFence(in: $0.current.markdown) }
    }

    private var canSave: Bool {
        guard !saving, savedNote == nil else { return false }
        switch destination {
        case .newNote: return !title.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .currentNote: return true
        case .existingNote: return selectedTarget != nil && openFence == nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(heading).font(.headline)
                switch destination {
                case .newNote:
                    TextField("Note Title", text: Binding(get: { title.title }, set: { title.edit($0) }))
                        .disabled(saving || savedNote != nil)
                    ReaderNotebookPicker(notebooks: notebooks, selection: $notebookID)
                        .disabled(saving || savedNote != nil)
                    if savedNote == nil { titleGenerationStatus }
                case .currentNote(let name):
                    Label(name, systemImage: "note.text")
                case .existingNote:
                    if let savedNote, let note = notes.first(where: { $0.id == savedNote }) {
                        Label(note.current.title, systemImage: "note.text")
                    } else if loadingNotes {
                        ProgressView("Loading Notes")
                    } else {
                        ReaderNoteDestinationPicker(notes: notes, selection: $selectedNote)
                            .disabled(saving)
                        if let openFence {
                            Text(ReaderAIAnswer.InsertionError.openCodeFence(line: openFence).localizedDescription)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ReaderMarkdownAnswerView(document: answer.document)
                    ForEach(references) { reference in
                        Label("S\(reference.number) · \(reference.target.label)", systemImage: "text.quote")
                            .font(.caption)
                    }
                }
                .padding(16)
            }
            .frame(minHeight: 120, idealHeight: 320, maxHeight: 480)
            Divider()
            if let failure {
                Text(failure)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                if let savedNote {
                    Button("Done") { dismiss() }
                    if let writer {
                        Button("Open Note") {
                            dismiss()
                            writer.openNote(savedNote)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("Cancel", role: .cancel) {
                        title.cancel()
                        dismiss()
                    }
                    .disabled(saving)
                    Button(isNewNote ? "Save Note" : "Append") { confirm() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSave)
                }
            }
            .padding(16)
        }
        .frame(idealWidth: 520)
        .task {
            guard isNewNote, !saving, case .local(let modelID) = titleModel else { return }
            await title.generate { try await ReaderAIAnswerTitleGenerator.generateLocally(markdown: answer.markdown, modelID: modelID) }
        }
        .task { await refreshNotes() }
        .onChange(of: selectedNote) { _, _ in failure = nil }
        .task(id: remoteRequest) {
            guard isNewNote, !saving, remoteRequest != nil, case .external(let model) = titleModel else { return }
            await title.generate { try await ReaderAIAnswerTitleGenerator.generateRemotely(markdown: answer.markdown, model: model) }
        }
        .onDisappear { title.cancel() }
        .interactiveDismissDisabled(saving)
    }

    @ViewBuilder
    private var titleGenerationStatus: some View {
        if title.phase == .generating {
            HStack {
                ProgressView().controlSize(.small)
                Text("Generating title…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if !title.wasEdited, !saving {
            if case .unavailable(let detail) = title.phase {
                Text(detail ?? String(appLocalized: "Title generation failed. You can enter a title."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if case .external(let model) = titleModel {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.displayName)
                    Text(model.endpoint.absoluteString).textSelection(.enabled)
                    Text("Only this answer will be sent to generate the title.")
                    Button("Generate Title with This Service") { remoteRequest = UUID() }
                }
                .font(.caption)
            }
        }
    }

    private func confirm() {
        guard canSave else { return }
        let confirmation: Confirmation
        let operation: UUID
        switch destination {
        case .newNote:
            confirmation = .newNote(title: title.title, notebookID: notebookID)
            operation = operationID
        case .currentNote:
            confirmation = .currentNote
            operation = operationID
        case .existingNote:
            guard let selectedNote else { return }
            confirmation = .existingNote(selectedNote)
            operation = existingOperations[selectedNote] ?? UUID()
            existingOperations[selectedNote] = operation
        }
        saving = true
        failure = nil
        title.cancel()
        remoteRequest = nil
        Task {
            defer { saving = false }
            do {
                savedNote = try await save(confirmation, operation)
            } catch {
                failure = error.localizedDescription
                await refreshNotes()
            }
        }
    }

    private func refreshNotes() async {
        if case .currentNote = destination { return }
        guard let writer, !loadingNotes else { return }
        loadingNotes = true
        defer { loadingNotes = false }
        do {
            let shelf = try await writer.shelf()
            guard !Task.isCancelled else { return }
            notes = shelf.notes
            notebooks = shelf.notebooks
            if !notebooks.contains(where: { $0.id == notebookID }) { notebookID = ReaderNotebook.defaultID }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
