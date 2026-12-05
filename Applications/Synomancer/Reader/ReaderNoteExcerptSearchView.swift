import SwiftUI

struct ReaderNoteSourceSearchView: View {
    let search: ReaderNoteSourceSearch
    let confirm: (UUID) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find in Current Edition").font(.headline)
            Text(search.edition.book.title).foregroundStyle(.secondary)
            if search.matches.isEmpty {
                ContentUnavailableView("No Matching Passage", systemImage: "magnifyingglass",
                                       description: Text("The current edition has no verified match in its available text."))
            } else {
                List(search.matches) { match in
                    Button {
                        selection = match.id
                    } label: {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(match.target.label).font(.headline)
                                if !match.context.isEmpty {
                                    Text(match.context).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                            Spacer()
                            Image(systemName: selection == match.id ? "largecircle.fill.circle" : "circle")
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == match.id ? .isSelected : [])
                }
                .listStyle(.plain)
                .disabled(saving)
                if search.hasMore {
                    Text("Showing the first \(search.matches.count) verified matches.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let failure {
                Text(failure).font(.callout).foregroundStyle(.red)
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Use This Location") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil || saving)
            }
        }
        .padding(20)
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 540, minHeight: 300, idealHeight: 480)
        #endif
    }

    private func save() {
        guard let selection, !saving else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await confirm(selection)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct ReaderNoteSourceTextView: View {
    let target: ReaderAICitationTarget
    let submit: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    private var matches: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && target.matches(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter Original Passage").font(.headline)
            Text("The original passage could not be recovered. Enter the complete cited text to verify it before searching.")
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .accessibilityLabel("Original Passage")
                .accessibilityIdentifier("OriginalCitationPassage")
            if !text.isEmpty, !matches {
                Text("The text does not match the complete original passage.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Find in Current Edition") { submit(text) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!matches)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 540, minHeight: 250, idealHeight: 330)
        #endif
    }
}
