import SwiftUI

extension EnvironmentValues {
    @Entry var readerAIAnswerNoteWriter: ReaderAIAnswerNoteWriter? = nil
}

@MainActor
final class ReaderAIAnswerNoteWriter {
    let save: @MainActor (ReaderAINoteDraft, String, UUID, UUID) async throws -> Void

    init(save: @escaping @MainActor (ReaderAINoteDraft, String, UUID, UUID) async throws -> Void) {
        self.save = save
    }
}

struct ReaderAIAnswerSaveView: View {
    enum Destination {
        case newNote
        case currentNote(String)
    }

    enum TitleModel {
        case local(String)
        case external(ReaderAIExternalModel)
    }

    let answer: ReaderAIAnswer
    let references: [ReaderAICitationReview.Reference]
    let destination: Destination
    let titleModel: TitleModel?
    let save: @MainActor (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: ReaderAIAnswerTitleDraft
    @State private var remoteRequest: UUID?
    @State private var saving = false
    @State private var failure: String?

    init(answer: ReaderAIAnswer, destination: Destination, references: [ReaderAICitationReview.Reference] = [],
         titleModel: TitleModel? = nil,
         save: @escaping @MainActor (String) async throws -> Void) {
        self.answer = answer
        self.references = references
        self.destination = destination
        self.titleModel = titleModel
        self.save = save
        _title = State(initialValue: ReaderAIAnswerTitleDraft(initialTitle: answer.suggestedTitle))
    }

    private var isNewNote: Bool {
        if case .newNote = destination { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(isNewNote ? "Save as New Note" : "Append to This Note").font(.headline)
                switch destination {
                case .newNote:
                    TextField("Note Title", text: Binding(get: { title.title }, set: { title.edit($0) }))
                        .disabled(saving)
                    titleGenerationStatus
                case .currentNote(let name):
                    Label(name, systemImage: "note.text")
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
                Button("Cancel", role: .cancel) {
                    title.cancel()
                    dismiss()
                }
                .disabled(saving)
                Button(isNewNote ? "Save Note" : "Append") { confirm() }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || (isNewNote && title.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            .padding(16)
        }
        .frame(idealWidth: 520)
        .task {
            guard isNewNote, !saving, case .local(let modelID) = titleModel else { return }
            await title.generate { try await ReaderAIAnswerTitleGenerator.generateLocally(markdown: answer.markdown, modelID: modelID) }
        }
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
                Text(detail ?? String(localized: "Title generation failed. You can enter a title."))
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
        guard !saving else { return }
        saving = true
        failure = nil
        let confirmedTitle = title.title
        title.cancel()
        remoteRequest = nil
        Task {
            defer { saving = false }
            do {
                try await save(confirmedTitle)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
