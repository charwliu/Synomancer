import SwiftUI

extension EnvironmentValues {
    @Entry var readerAIAnswerNoteWriter: ReaderAIAnswerNoteWriter? = nil
}

@MainActor
final class ReaderAIAnswerNoteWriter {
    let save: @MainActor (ReaderAIAnswer, String, UUID, UUID) async throws -> Void

    init(save: @escaping @MainActor (ReaderAIAnswer, String, UUID, UUID) async throws -> Void) {
        self.save = save
    }
}

struct ReaderAIAnswerSaveView: View {
    enum Destination {
        case newNote
        case currentNote(String)
    }

    let answer: ReaderAIAnswer
    let destination: Destination
    let save: @MainActor (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var saving = false
    @State private var failure: String?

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
                    TextField("Note Title", text: $title)
                        .disabled(saving)
                case .currentNote(let name):
                    Label(name, systemImage: "note.text")
                }
            }
            .padding(16)
            Divider()
            ScrollView {
                ReaderMarkdownAnswerView(document: answer.document)
                    .padding(16)
            }
            .frame(minHeight: 180, idealHeight: 320, maxHeight: 480)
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
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                Button(isNewNote ? "Save Note" : "Append") { confirm() }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || (isNewNote && title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            .padding(16)
        }
        .frame(idealWidth: 520)
        .onAppear { title = answer.suggestedTitle }
        .interactiveDismissDisabled(saving)
    }

    private func confirm() {
        guard !saving else { return }
        saving = true
        failure = nil
        let confirmedTitle = title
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
