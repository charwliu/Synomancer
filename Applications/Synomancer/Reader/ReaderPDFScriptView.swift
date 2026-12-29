import SwiftUI
import UniformTypeIdentifiers

struct ReaderPDFScriptRequest: Identifiable {
    let id = UUID()
    let books: [ReaderBook]
    let library: ReaderLibrary
    let account: UUID
}

struct ReaderPDFScriptView: View {
    private struct Preview: Identifiable {
        let book: ReaderBook
        let result: Result<ReaderPDFScriptRunner.Plan, any Error>
        var id: String { book.id }
    }

    private enum Picker: String, Identifiable {
        case loadScript, outputFolder
        var id: String { rawValue }
    }

    let request: ReaderPDFScriptRequest
    // nil presents the batch editor in its own window.
    var inlineVisible: Bool? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var cloud = ReaderCloudController.shared
    @State private var script = """
    // Set a text field in each selected PDF.
    // pdf.setField("Name", "Example");
    """
    @State private var previews: [Preview] = []
    @State private var task: Task<Void, Never>?
    @State private var picker: Picker?
    @State private var importing = false
    @State private var exportingScript = false
    @State private var error: String?
    @State private var status: String?
    private let runner = ReaderPDFScriptRunner()

    var body: some View {
        Group {
            if let inlineVisible {
                if inlineVisible { editor }
            } else {
                NavigationStack {
                    editor
                        .padding()
                        .navigationTitle("PDF Scripts")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 580, minHeight: 420)
                #endif
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: picker == .outputFolder ? [.folder] : [.javaScript]) {
            handleImport($0)
        }
        .fileExporter(isPresented: $exportingScript, document: ScriptFile(source: script),
                      contentType: .javaScript, defaultFilename: "PDF Script.js") { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .alert("PDF Scripts", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
        .onDisappear { task?.cancel() }
        .onChange(of: cloud.libraryRevision) {
            task?.cancel()
            if inlineVisible == nil { dismiss() }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if inlineVisible == nil { Text("\(request.books.count) PDF files").font(.subheadline) }
                Spacer()
                Button("Open Script…") { importFile(.loadScript) }.disabled(task != nil)
                Button("Save Script…") { exportingScript = true }
            }
            Text("Read or set form fields with pdf.getField and pdf.setField, or rotate pages with pdf.rotatePage. Only run scripts you trust.")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $script)
                .font(.system(.body, design: .monospaced))
                .accessibilityLabel("JavaScript")
                .frame(minHeight: 135)
                .border(.secondary.opacity(0.25))
                .disabled(task != nil)
                .onChange(of: script) { previews = []; status = nil }
            if !previews.isEmpty {
                List(previews) { preview in
                    Section(preview.book.title) {
                        switch preview.result {
                        case .success(let plan):
                            if plan.isEmpty { Text("No changes").foregroundStyle(.secondary) }
                            ForEach(plan.displayedChanges, id: \.name) { change in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(change.name).font(.headline)
                                    Text("\(change.before) → \(change.after)").font(.callout)
                                }
                            }
                            ForEach(plan.rotations, id: \.page) { rotation in
                                Text("Page \(rotation.page): \(rotation.before)° → \(rotation.after)°")
                            }
                        case .failure(let failure):
                            Text(failure.localizedDescription).foregroundStyle(.red)
                        }
                    }
                }.listStyle(.plain)
                .frame(minHeight: inlineVisible == nil ? nil : 155)
            }
            if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
            let layout = inlineVisible == nil ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
            layout {
                if task != nil { ProgressView().controlSize(.small) }
                if inlineVisible == nil { Spacer() }
                Button("Preview Changes", action: preview).disabled(task != nil || script.isEmpty)
                Button("Export PDF Copies…") { importFile(.outputFolder) }
                    .disabled(task != nil || !canExport)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var canExport: Bool {
        previews.contains { (try? $0.result.get().isEmpty) == false }
    }

    private func importFile(_ type: Picker) {
        picker = type
        importing = true
    }

    private func handleImport(_ result: Result<URL, any Error>) {
        do {
            let url = try result.get()
            if picker == .outputFolder {
                export(to: url)
            } else {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: 65_537) ?? Data()
                guard data.count <= 65_536, let source = String(data: data, encoding: .utf8) else {
                    throw ReaderPDFScriptRunner.Failure.invalidScript
                }
                script = source
            }
        } catch { self.error = error.localizedDescription }
    }

    private func preview() {
        let source = script
        previews = []
        status = nil
        task = Task {
            defer { task = nil }
            for book in request.books {
                do {
                    try Task.checkCancellation()
                    let url: URL
                    if let id = book.pdfRevisionID {
                        guard let revision = try await request.library.pdfRevision(id, for: book.id) else {
                            throw ReaderFailure.missingBook
                        }
                        url = try await cloud.file(for: revision, library: request.library, account: request.account)
                    } else {
                        url = try await cloud.file(for: book, library: request.library, account: request.account)
                    }
                    let plan = try await runner.preview(source: url, title: book.title, script: source)
                    previews.append(.init(book: book, result: .success(plan)))
                } catch is CancellationError {
                    return
                } catch {
                    previews.append(.init(book: book, result: .failure(error)))
                }
            }
        }
    }

    private func export(to folder: URL) {
        task = Task {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer {
                if scoped { folder.stopAccessingSecurityScopedResource() }
                task = nil
            }
            var count = 0
            var failures: [String] = []
            for preview in previews {
                guard !Task.isCancelled else { return }
                guard let plan = try? preview.result.get(), !plan.isEmpty else { continue }
                do {
                    let bytes = try await runner.export(plan)
                    try Task.checkCancellation()
                    try writeCopy(bytes, named: preview.book.title, to: folder)
                    count += 1
                } catch is CancellationError {
                    return
                } catch {
                    failures.append("\(preview.book.title): \(error.localizedDescription)")
                }
            }
            status = String(appLocalized: "Exported \(count) PDF copies.")
            if !failures.isEmpty { error = failures.joined(separator: "\n") }
        }
    }

    private func writeCopy(_ data: Data, named title: String, to folder: URL) throws {
        let safeTitle = String(title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").prefix(80))
        let stem = safeTitle.isEmpty ? "PDF" : safeTitle
        var suffix = 1
        while true {
            let name = suffix == 1 ? "\(stem) - Edited.pdf" : "\(stem) - Edited \(suffix).pdf"
            let url = folder.appending(path: name)
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                suffix += 1
            }
        }
    }

    private struct ScriptFile: FileDocument {
        static let readableContentTypes: [UTType] = [.javaScript]
        let source: String

        init(source: String) { self.source = source }
        init(configuration: ReadConfiguration) throws {
            guard let data = configuration.file.regularFileContents, let source = String(data: data, encoding: .utf8) else {
                throw ReaderPDFScriptRunner.Failure.invalidScript
            }
            self.source = source
        }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: Data(source.utf8))
        }
    }
}
