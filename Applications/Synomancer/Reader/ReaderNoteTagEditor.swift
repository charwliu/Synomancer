import SwiftUI

struct ReaderNoteTagEditor: View {
    struct Request: Identifiable {
        let id = UUID()
        var tag: ReaderNoteTag?
        var noteID: UUID?
    }

    enum Action {
        case create(String, noteID: UUID?)
        case rename(UUID, String)
        case delete(UUID)
    }

    let request: Request
    let apply: @MainActor (Action) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var saving = false
    @State private var confirmsDeletion = false
    @State private var error: String?

    init(request: Request, apply: @escaping @MainActor (Action) async throws -> Void) {
        self.request = request
        self.apply = apply
        _name = State(initialValue: request.tag?.name ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.tag == nil ? "New Tag" : "Edit Tag").font(.headline)
            TextField("Tag Name", text: $name).textFieldStyle(.roundedBorder).disabled(saving)
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack {
                if request.tag != nil {
                    Button("Delete Tag", role: .destructive) { confirmsDeletion = true }.disabled(saving)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.disabled(saving)
                Button("Save") {
                    if let tag = request.tag { save(.rename(tag.id, name)) }
                    else { save(.create(name, noteID: request.noteID)) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(idealWidth: 360)
        .interactiveDismissDisabled(saving)
        .confirmationDialog("Remove this tag from all notes?", isPresented: $confirmsDeletion, titleVisibility: .visible) {
            if let tag = request.tag {
                Button("Delete Tag", role: .destructive) { save(.delete(tag.id)) }
            }
        }
    }

    private func save(_ action: Action) {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await apply(action)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
