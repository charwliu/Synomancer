import SwiftUI

struct ReaderNotebookPicker: View {
    let notebooks: [ReaderNotebook]
    @Binding var selection: UUID

    var body: some View {
        Picker("Notebook", selection: $selection) {
            ForEach(notebooks) { notebook in
                Text(notebook.name).tag(notebook.id)
            }
        }
    }
}

struct ReaderNotebookEditor: View {
    struct Request: Identifiable {
        enum Kind {
            case create
            case rename(ReaderNotebook)
            case delete(ReaderNotebook)
        }

        let id = UUID()
        let kind: Kind

        var heading: LocalizedStringKey {
            switch kind {
            case .create: "New Notebook"
            case .rename: "Rename Notebook"
            case .delete: "Delete Notebook"
            }
        }
    }

    enum Action {
        case create(String)
        case rename(UUID, String)
        case delete(UUID, movingNotesTo: UUID)
    }

    let request: Request
    let notebooks: [ReaderNotebook]
    let apply: @MainActor (Action) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var destination = ReaderNotebook.defaultID
    @State private var saving = false
    @State private var error: String?

    private var deleting: Bool {
        if case .delete = request.kind { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.heading).font(.headline)
            if case .delete(let source) = request.kind {
                Text("Move notes from “\(source.name)” to another notebook.")
                ReaderNotebookPicker(notebooks: notebooks.filter { $0.id != source.id }, selection: $destination)
            } else {
                TextField("Notebook Name", text: $name).textFieldStyle(.roundedBorder)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .disabled(saving)
                Button(deleting ? "Move Notes and Delete" : "Save", role: deleting ? .destructive : nil) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(saving || (!deleting && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(20)
        .frame(idealWidth: 420)
        .interactiveDismissDisabled(saving)
        .task {
            if case .rename(let notebook) = request.kind { name = notebook.name }
        }
    }

    private func save() {
        let action: Action
        switch request.kind {
        case .create: action = .create(name)
        case .rename(let notebook): action = .rename(notebook.id, name)
        case .delete(let notebook): action = .delete(notebook.id, movingNotesTo: destination)
        }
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
