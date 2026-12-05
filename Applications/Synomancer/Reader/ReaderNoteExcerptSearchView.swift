import SwiftUI

struct ReaderNoteExcerptSearchView: View {
    let search: ReaderNoteExcerptSearch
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
