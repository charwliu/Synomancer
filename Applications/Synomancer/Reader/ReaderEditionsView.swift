import SwiftUI
import UniformTypeIdentifiers

struct ReaderEditionsView: View {
    let book: ReaderBook
    let library: ReaderLibrary
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editions: [ReaderDerivedEPUB] = []
    @State private var busy = false
    @State private var error: String?
    #if os(macOS)
    @State private var converter = ""
    @State private var importing = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                Section(book.title) {
                    editionButton(nil, title: String(appLocalized: "Original AZW3"))
                    ForEach(editions) { edition in
                        editionButton(edition, title: edition.converter)
                    }
                }
                #if os(macOS)
                Section("Import Derived EPUB") {
                    TextField("Converter name and version", text: $converter)
                    Button("Choose EPUB…") { importing = true }
                        .disabled(converter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                #endif
                if busy { ProgressView() }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .disabled(busy)
            .formStyle(.grouped)
            .navigationTitle("Reading Editions")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(busy)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 310)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.epub], onCompletion: importEPUB)
        #endif
        .task {
            do { editions = try await library.derivedEPUBs(for: book.generation) }
            catch { self.error = error.localizedDescription }
        }
    }

    #if os(macOS)
    private func importEPUB(_ result: Result<URL, any Error>) {
        do {
            let source = try result.get()
            save { _ = try await library.importDerivedEPUB(from: source, converter: converter, for: book) }
        } catch let issue as CocoaError where issue.code == .userCancelled {
            return
        } catch { self.error = error.localizedDescription }
    }
    #endif

    private func editionButton(_ edition: ReaderDerivedEPUB?, title: String) -> some View {
        Button {
            save { try await library.selectEdition(edition?.id, for: book) }
        } label: {
            HStack {
                VStack(alignment: .leading) {
                    Text(verbatim: title)
                    if let edition {
                        Text(edition.createdAt, format: .dateTime.year().month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if book.epubRevisionID == edition?.id { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(book.epubRevisionID == edition?.id ? .isSelected : [])
    }

    private func save(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await operation()
                changed()
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
