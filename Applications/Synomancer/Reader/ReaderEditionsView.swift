import SwiftUI
import UniformTypeIdentifiers

struct ReaderEditionsView: View {
    let book: ReaderBook
    let library: ReaderLibrary
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var editions: [ReaderDerivedEPUB] = []
    @State private var editingEdition: ReaderDerivedEPUB?
    @State private var busy = false
    @State private var error: String?
    @State private var account: UUID?
    private let cloud = ReaderCloudController.shared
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
                        VStack(alignment: .leading, spacing: 5) {
                            editionButton(edition, title: edition.details?.customTitle ?? edition.converter)
                            if edition.details?.customTitle != nil {
                                Text(verbatim: edition.converter).font(.caption).foregroundStyle(.secondary)
                            }
                            if let note = edition.details?.note, !note.isEmpty {
                                Text(verbatim: note).font(.caption).foregroundStyle(.secondary)
                            }
                            Button("编辑版本信息…") { editingEdition = edition }
                                .buttonStyle(.borderless)
                        }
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
            account = cloud.libraryRevision
            do { editions = try await library.derivedEPUBs(for: book.generation) }
            catch { self.error = error.localizedDescription }
        }
        .onChange(of: cloud.libraryRevision) { dismiss() }
        .sheet(item: $editingEdition) { edition in
            ReaderRevisionDetailsEditor(id: edition.id, details: edition.details) { details in
                guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                try await library.updateRevisionDetails(details, editionID: edition.id, kind: .epubRevision,
                                                        scope: book.generation, expected: edition.details)
                cloud.requestSync()
                editions = try await library.derivedEPUBs(for: book.generation)
            }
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

struct ReaderPDFVersionsView: View {
    let book: ReaderBook
    let library: ReaderLibrary
    let account: UUID
    let opened: (ReaderDirectBook) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var history: ReaderLibrary.PDFVersionHistory?
    @State private var archived: ReaderLibrary.PDFVersionHistory?
    @State private var confirmation: Change?
    @State private var replacement: ReaderLibrary.PDFOriginalReplacement?
    @State private var editingRevision: ReaderPDFRevision?

    private enum Change {
        case replace(ReaderPDFRevision)
        case delete(ReaderPDFRevision, ReaderBookGeneration)

        var title: LocalizedStringKey {
            switch self {
            case .replace: "替换原件？"
            case .delete: "删除修订？"
            }
        }

        var explanation: LocalizedStringKey {
            switch self {
            case .replace: "选中的修订将成为新原件。能匹配到页面的批注和书签会迁移，旧原件及其引用会归档保留。"
            case .delete: "此修订将从版本列表移除，删除记录会同步到其他设备。"
            }
        }
    }
    @State private var work: Task<Void, Never>?
    @State private var checkingFiles = false
    @State private var error: String?
    private let cloud = ReaderCloudController.shared

    var body: some View {
        NavigationStack {
            Form {
                if let history {
                    Section {
                        versionRow("原件", file: history.report.original,
                                   current: history.report.book.pdfRevisionID == nil) {
                            runPreview { try await library.openVerifiedOriginal(history.report) }
                        }
                    } header: {
                        Text(verbatim: history.report.book.title)
                    }
                    Section("修订记录") {
                        if let id = history.report.book.pdfRevisionID,
                           !history.revisions.contains(where: { $0.id == id }) {
                            versionRow("记录尚未同步", file: history.report.revision, current: true)
                        }
                        ForEach(history.revisions) { revision in
                            revisionRow(revision, in: history)
                        }
                        if history.revisions.isEmpty && history.report.book.pdfRevisionID == nil {
                            Text("这本书还没有修订记录").foregroundStyle(.secondary)
                        }
                    }
                    if let archived {
                        Section("旧原件与修订") {
                            versionRow("已归档的原件", file: archived.report.original, current: false) {
                                runPreview { try await library.openVerifiedOriginal(archived.report) }
                            }
                            ForEach(archived.revisions) { revision in
                                revisionRow(revision, in: archived)
                            }
                        }
                    }
                    Button("核验与定位文件…", systemImage: "folder.badge.questionmark") { checkingFiles = true }
                } else if error == nil {
                    ProgressView()
                }
                if let error {
                    Text(verbatim: error).foregroundStyle(.red)
                    Button("重试") { reload() }
                }
            }
            .disabled(work != nil)
            .formStyle(.grouped)
            .navigationTitle("管理版本")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 380)
        #endif
        .onAppear { reload() }
        .onChange(of: cloud.libraryRevision) { dismiss() }
        .onDisappear { work?.cancel() }
        .confirmationDialog(confirmation?.title ?? "管理版本", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { change in
            switch change {
            case .replace(let revision):
                Button("替换原件", role: .destructive) { replace(revision) }
            case .delete(let revision, let scope):
                Button("删除修订", role: .destructive) {
                    run {
                        try await library.retirePDFRevision(revision.id, in: scope)
                        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        cloud.requestSync()
                        try await loadHistory()
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { change in
            Text(change.explanation)
        }
        .alert("已替换原件", isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { _ in
            Button("完成") { dismiss() }
        } message: { result in
            Text("有 \(result.archivedMarks) 条批注和 \(result.archivedBookmarks) 个书签找不到对应页面，已保留在归档中。")
        }
        .sheet(isPresented: $checkingFiles, onDismiss: reload) {
            ReaderFileAvailabilityView(scope: book.generation, account: account, openOriginal: show)
        }
        .sheet(item: $editingRevision) { revision in
            ReaderRevisionDetailsEditor(id: revision.id, details: revision.details) { details in
                guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
                try await library.updateRevisionDetails(details, editionID: revision.id, kind: .pdfRevision,
                                                        scope: scope, expected: revision.details)
                cloud.requestSync()
                try await loadHistory()
            }
        }
    }

    private func revisionRow(_ revision: ReaderPDFRevision, in history: ReaderLibrary.PDFVersionHistory) -> some View {
        let current = revision.id == history.report.book.pdfRevisionID
        let copy = history.offlineCopies[revision.id]
        let file = current ? history.report.revision : copy.map {
            ReaderBookFolder.Availability.File(state: .verified, url: $0.url, cloudAsset: false)
        }
        return VStack(alignment: .leading, spacing: 5) {
            versionRow("修订 \(revision.id.prefix(8))", name: revision.details?.customTitle,
                       file: file, current: current, preview: copy.map { item in
                {
                    runPreview {
                        try await library.openOfflineEdition(item, report: history.report, includingSelected: true)
                    }
                }
            })
            Text("\(revision.createdAt.formatted()) · \(revision.pages.count) 页")
                .font(.caption).foregroundStyle(.secondary)
            if let note = revision.details?.note, !note.isEmpty {
                Text(verbatim: note).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if revision.retired != true {
                    Button("编辑版本信息…") { editingRevision = revision }
                }
                if history.report.book.supersededByPDFOriginal == nil, revision.retired != true,
                   revision.file.fingerprint != history.report.book.id {
                    Button("替换原件…") { confirmation = .replace(revision) }
                }
                if !current && revision.retired != true &&
                    !history.revisions.contains(where: { $0.parentID == revision.id }) &&
                    revision.id != book.promotedPDFRevisionID {
                    Button("删除修订…", role: .destructive) {
                        confirmation = .delete(revision, history.report.book.generation)
                    }
                }
            }
            .buttonStyle(.borderless)
        }
    }

    private func versionRow(_ title: LocalizedStringKey, name: String? = nil,
                            file: ReaderBookFolder.Availability.File?, current: Bool,
                            preview: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let name { Text(verbatim: name) } else { Text(title) }
                if current { Text("当前版本").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if file?.state == .verified, let preview {
                    Button("单独打开", action: preview)
                        .buttonStyle(.borderless)
                }
            }
            Text(verbatim: file?.state.displayName ?? String(appLocalized: "本机未核验"))
                .font(.caption)
                .foregroundStyle(file?.state == .verified ? Color.secondary : Color.orange)
            if let path = file?.url?.userVisiblePath {
                Text(verbatim: path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func reload() {
        run { try await loadHistory() }
    }

    private func loadHistory() async throws {
        let loaded = try await library.pdfVersionHistory(for: book.generation)
        let previous: ReaderLibrary.PDFVersionHistory?
        if let scope = loaded.report.book.previousPDFOriginal {
            previous = try? await library.pdfVersionHistory(for: scope)
        } else {
            previous = nil
        }
        try Task.checkCancellation()
        guard account == cloud.libraryRevision else { return }
        history = loaded
        archived = previous
    }

    private func replace(_ revision: ReaderPDFRevision) {
        run {
            _ = try await cloud.file(for: revision, library: library, account: account)
            let result = try await library.replacePDFOriginal(with: revision.id, in: book.generation)
            guard account == cloud.libraryRevision else { return }
            replacement = result
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            cloud.requestSync()
        }
    }

    private func runPreview(_ open: @escaping @MainActor () async throws -> ReaderDirectBook) {
        run {
            let edition = try await open()
            try Task.checkCancellation()
            show(edition)
        }
    }

    private func show(_ edition: ReaderDirectBook) {
        guard account == cloud.libraryRevision else { return }
        dismiss()
        opened(edition)
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        error = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }
}

private struct ReaderRevisionDetailsEditor: View {
    let id: String
    let save: @MainActor (ReaderRevisionDetails) async throws -> Void
    let initialDetails: ReaderRevisionDetails
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var note: String
    @State private var saving = false
    @State private var error: String?

    init(id: String, details: ReaderRevisionDetails?, save: @escaping @MainActor (ReaderRevisionDetails) async throws -> Void) {
        self.id = id
        self.save = save
        let initialDetails = details ?? ReaderRevisionDetails(title: "", note: "")
        self.initialDetails = initialDetails
        _title = State(initialValue: initialDetails.title)
        _note = State(initialValue: initialDetails.note)
    }

    var body: some View {
        let details = ReaderRevisionDetails(title: title, note: note)
        NavigationStack {
            Form {
                TextField("版本名称", text: $title)
                TextField("版本备注", text: $note, axis: .vertical).lineLimit(3...8)
                LabeledContent("记录 ID") { Text(verbatim: id).textSelection(.enabled) }
                if !details.isValid {
                    Text("版本名称最多 256 字节，备注最多 2,048 字节。").foregroundStyle(.red)
                }
                if let error { Text(verbatim: error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("编辑版本信息")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saving = true
                        error = nil
                        Task {
                            defer { saving = false }
                            do {
                                try await save(details)
                                dismiss()
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled(saving || !details.isValid || details == initialDetails)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 300)
        #endif
    }
}
