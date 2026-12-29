import SwiftUI
import UniformTypeIdentifiers

struct ReaderEditionsView: View {
    let book: ReaderBook
    let library: ReaderLibrary
    let changed: () -> Void
    @State private var editions: [ReaderDerivedEPUB] = []
    @State private var busy = false
    @State private var error: String?
    @State private var account: UUID?
    private let cloud = ReaderCloudController.shared
    #if os(macOS)
    @State private var converter = ""
    @State private var importing = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Original AZW3")
                Spacer()
                editionActions(nil)
            }
            ForEach(editions) { edition in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .top) {
                        ReaderRevisionDetailsEditor(id: edition.id, details: edition.details,
                                                    fallback: Text(verbatim: edition.converter)) { details, expected in
                            guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                            try await library.updateRevisionDetails(details, editionID: edition.id, kind: .epubRevision,
                                                                    scope: book.generation, expected: expected)
                            cloud.requestSync()
                            editions = try await library.derivedEPUBs(for: book.generation)
                        }
                        Spacer()
                        editionActions(edition)
                    }
                    if edition.details?.customTitle != nil {
                        Text(verbatim: edition.converter).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(edition.createdAt, format: .dateTime.year().month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            #if os(macOS)
            Divider()
            Text("Import Derived EPUB").font(.headline)
            TextField("Converter name and version", text: $converter)
                .textFieldStyle(.roundedBorder)
            Button("Choose EPUB…") { importing = true }
                .disabled(converter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #endif
            if busy { ProgressView() }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .disabled(busy)
        .modifier(ReaderRevisionTapScope())
        #if os(macOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.epub], onCompletion: importEPUB)
        #endif
        .task {
            account = cloud.libraryRevision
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

    @ViewBuilder
    private func editionActions(_ edition: ReaderDerivedEPUB?) -> some View {
        if book.epubRevisionID == edition?.id {
            Text("当前版本").font(.caption).foregroundStyle(.secondary)
        } else {
            Button("Select") {
                save { try await library.selectEdition(edition?.id, for: book) }
            }
            .buttonStyle(.borderless)
        }
        #if os(macOS)
        ReaderRevealFileButton {
            Task {
                do {
                    guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                    let url: URL
                    if let edition { url = try await library.file(for: edition) }
                    else { url = try await library.file(for: book) }
                    guard account == cloud.libraryRevision else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } catch { self.error = error.localizedDescription }
            }
        }
        #endif
    }

    private func save(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, account == cloud.libraryRevision else { return }
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                try await operation()
                guard account == cloud.libraryRevision else { return }
                changed()
                editions = try await library.derivedEPUBs(for: book.generation)
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct ReaderPDFVersionsView: View {
    let report: ReaderBookFolder.Availability
    let account: UUID
    let refreshID: UUID
    let opened: (ReaderDirectBook) -> Void
    let selectRevision: (String) -> Void
    let refreshRevision: () async throws -> Void
    let replaced: ((ReaderLibrary.PDFOriginalReplacement) -> Void)?
    private let library = ReaderLibrary.shared
    private var book: ReaderBook { report.book }

    @State private var history: ReaderLibrary.PDFVersionHistory?
    @State private var archived: ReaderLibrary.PDFVersionHistory?
    @State private var repairParent: String?
    @State private var choosingRepair = false
    @State private var confirmation: Change?
    private enum Change {
        case replace(ReaderPDFRevision)
        case trash(ReaderLibrary.OfflineEdition, ReaderBookFolder.Availability)
        case delete(ReaderPDFRevision, ReaderBookGeneration, ReaderBookFolder.Availability?)

        var title: LocalizedStringKey {
            switch self {
            case .replace: "替换原件？"
            case .trash: "将修订文件移到废纸篓？"
            case .delete(_, _, .some): "切回原件并删除修订记录？"
            case .delete: "删除修订记录？"
            }
        }

        var explanation: LocalizedStringKey {
            switch self {
            case .replace: "选中的修订将成为新原件。能匹配到页面的批注和书签会迁移，旧原件及其引用会归档保留。"
            case .delete(_, _, .some): "修订文件已丢失。将切回已核验的原件，删除修订记录并同步到其他设备。"
            case .delete: "保留修订文件。删除记录会同步到其他设备。"
            case .trash: "保留修订记录。此文件可能是唯一副本，移动同步目录中的文件可能影响其他设备。"
            }
        }
    }
    @State private var work: Task<Void, Never>?
    @State private var error: String?
    private let cloud = ReaderCloudController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let history {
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
                if let archived {
                    Divider()
                    Text("旧原件与修订").font(.headline)
                    versionRow("已归档的原件", file: archived.report.original, current: false) {
                        runPreview { try await library.openVerifiedOriginal(archived.report) }
                    }
                    ForEach(archived.revisions) { revision in
                        revisionRow(revision, in: archived)
                    }
                }
            } else if error == nil {
                ProgressView().controlSize(.small)
            }
            if let error {
                Text(verbatim: error).foregroundStyle(.red)
                Button("重试") { reload() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(work != nil)
        .task(id: refreshID) {
            do { try await loadHistory() }
            catch is CancellationError {}
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onDisappear { work?.cancel() }
        .fileImporter(isPresented: $choosingRepair, allowedContentTypes: [.pdf]) { result in
            guard let parent = repairParent else { return }
            repairParent = nil
            run {
                let source = try result.get()
                _ = try await library.importPDFFontRepair(from: source, in: book.generation, expectedParent: parent)
                guard account == cloud.libraryRevision else { return }
                NotificationCenter.default.post(name: .readerPDFEditsChanged, object: book.id)
                NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                cloud.requestSync()
                try await refreshRevision()
            }
        }
        .confirmationDialog(confirmation?.title ?? "管理版本", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { change in
            switch change {
            case .replace(let revision):
                Button("替换原件", role: .destructive) { replace(revision) }
            case .trash(let copy, let report):
                Button("移到废纸篓", role: .destructive) {
                    run {
                        try await library.trashPDFRevisionFile(copy, report: report)
                        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        try await loadHistory()
                    }
                }
            case .delete(let revision, let scope, let missing):
                Button(missing == nil ? "删除修订记录" : "切回原件并删除修订记录", role: .destructive) {
                    run {
                        try await library.retirePDFRevision(revision.id, in: scope, revertingMissingCurrent: missing)
                        NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
                        cloud.requestSync()
                        if missing == nil { try await loadHistory() }
                        else { NotificationCenter.default.post(name: .readerPDFEditsChanged, object: scope.bookID) }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { change in
            if case .trash(let copy, _) = change {
                Text("\(Text(change.explanation))\n\n\(Text(verbatim: copy.url.userVisiblePath))")
            } else { Text(change.explanation) }
        }
    }

    private func revisionRow(_ revision: ReaderPDFRevision, in history: ReaderLibrary.PDFVersionHistory) -> some View {
        let current = revision.id == history.report.book.pdfRevisionID
        let copy = history.offlineCopies[revision.id]
        let file: ReaderBookFolder.Availability.File?
        if current { file = history.report.revision }
        else if let copy { file = .init(state: .verified, url: copy.url, cloudAsset: false) }
        else if history.missingFiles.contains(revision.id) { file = .init(state: .missing, url: nil, cloudAsset: false) }
        else { file = nil }
        return VStack(alignment: .leading, spacing: 5) {
            versionRow("修订 \(revision.id.prefix(8))", revision: revision,
                       file: file, current: current && history.report.book.generation == book.generation, preview: copy.map { item in
                {
                    runPreview {
                        try await library.openOfflineEdition(item, report: history.report, includingSelected: true)
                    }
                }
            })
            Text("\(revision.createdAt.formatted()) · \(revision.pages.count) 页")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                if current, file?.state == .verified, revision.retired != true,
                   history.report.book.generation == book.generation {
                    Button("导入字体流修复版…") {
                        repairParent = revision.id
                        choosingRepair = true
                    }
                    .help("仅接受补齐字体流长度的增量修复。导入后设为当前版本，保留旧修订。")
                }
                if !current, copy != nil, revision.retired != true, history.report.book.generation == book.generation {
                    Button("设为当前版本") { selectRevision(revision.id) }
                }
                if !current, let copy, revision.retired != true, revision.id != book.promotedPDFRevisionID {
                    Button("仅将修订文件移到废纸篓…", role: .destructive) {
                        confirmation = .trash(copy, history.report)
                    }
                }
                if file != nil, file?.state != .missing, history.report.book.supersededByPDFOriginal == nil, revision.retired != true,
                   revision.file.fingerprint != history.report.book.id {
                    Button("替换原件…") { confirmation = .replace(revision) }
                }
                let canRevert = current && file?.state == .missing && file?.cloudAsset == false &&
                    history.report.original.state == .verified && history.report.book.supersededByPDFOriginal == nil
                if (!current || canRevert) && revision.retired != true &&
                    !history.revisions.contains(where: { $0.parentID == revision.id }) &&
                    revision.id != book.promotedPDFRevisionID {
                    Button(canRevert ? "切回原件并删除修订记录…" : "删除修订记录…", role: .destructive) {
                        confirmation = .delete(revision, history.report.book.generation, canRevert ? history.report : nil)
                    }
                }
            }
            .buttonStyle(.borderless)
        }
    }

    private func versionRow(_ title: LocalizedStringKey, revision: ReaderPDFRevision? = nil,
                            file: ReaderBookFolder.Availability.File?, current: Bool,
                            preview: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top) {
                if let revision {
                    ReaderRevisionDetailsEditor(id: revision.id, details: revision.details,
                                                fallback: Text(title), editable: revision.retired != true) { details, expected in
                        guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
                        let scope = ReaderBookGeneration(bookID: revision.bookID, number: revision.libraryGeneration ?? 0)
                        try await library.updateRevisionDetails(details, editionID: revision.id, kind: .pdfRevision,
                                                                scope: scope, expected: expected)
                        cloud.requestSync()
                        try await loadHistory()
                    }
                } else { Text(title) }
                if current { Text("当前版本").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if file?.state == .verified, let preview {
                    Button("单独打开", action: preview)
                        .buttonStyle(.borderless)
                }
            }
            if !current && (file == nil || file?.state == .missing) {
                Text("文件不在本机").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(verbatim: file?.state.displayName ?? String(appLocalized: "本机未核验"))
                    .font(.caption)
                    .foregroundStyle(file?.state == .verified ? Color.secondary : Color.orange)
            }
            if let file, let url = file.url {
                ReaderBookFilePath(url: url, state: file.state).foregroundStyle(.secondary)
            }
        }
    }

    private func reload() {
        run { try await loadHistory() }
    }

    private func loadHistory() async throws {
        let loaded = try await library.pdfVersionHistory(using: report)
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
            replaced?(result)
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

struct ReaderRevealFileButton: View {
    let reveal: () -> Void
    #if os(macOS)
    private let title: LocalizedStringKey = "Show in Finder"
    #else
    private let title: LocalizedStringKey = "Show Folder in Files"
    #endif

    var body: some View {
        Button(action: reveal) {
            Label(title, systemImage: "arrow.right.circle.fill")
                .labelStyle(.iconOnly)
                #if os(iOS)
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(title)
    }
}

struct ReaderBookFilePath: View {
    let url: URL
    let state: ReaderBookFolder.Availability.State
    #if os(iOS)
    @State private var browsing = false
    @State private var directory: ReaderImportSource?

    private func revealFolder() {
        let folder = ReaderImportSource(url.deletingLastPathComponent())
        directory = folder
        // Files accepts a folder URL on supported systems. Keep the system
        // picker as a fallback, separate from the flows that rebind originals.
        var components = URLComponents(url: folder.url, resolvingAgainstBaseURL: true)
        components?.scheme = "shareddocuments"
        guard let target = components?.url else { browsing = true; return }
        UIApplication.shared.open(target) { opened in
            if opened { directory = nil }
            else { browsing = true }
        }
    }
    #endif

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 4) {
            let path = url.userVisiblePath
            Text(verbatim: path).font(.caption).lineLimit(1).truncationMode(.middle)
                .textSelection(.enabled).help(Text(verbatim: path))
            #if os(macOS)
            if url.isFileURL, state == .verified || state == .changed || state == .download {
                ReaderRevealFileButton { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            #elseif os(iOS)
            if url.isFileURL, state == .verified {
                ReaderRevealFileButton(reveal: revealFolder)
                    .fileImporter(isPresented: $browsing, allowedContentTypes: [.item]) { _ in }
                    .fileDialogDefaultDirectory(directory?.url)
                    .onChange(of: browsing) { if !browsing { directory = nil } }
            }
            #endif
        }
    }
}

private extension EnvironmentValues {
    @Entry var revisionTap: CGPoint? = nil
}

struct ReaderRevisionTapScope: ViewModifier {
    @State private var tap: CGPoint?

    func body(content: Content) -> some View {
        content
            .environment(\.revisionTap, tap)
            .simultaneousGesture(SpatialTapGesture(coordinateSpace: .global).onEnded { tap = $0.location })
    }
}

private struct ReaderRevisionDetailsEditor: View {
    let id: String
    let details: ReaderRevisionDetails?
    let fallback: Text
    var editable = true
    let save: @MainActor (ReaderRevisionDetails, ReaderRevisionDetails?) async throws -> Void

    private enum Field { case title, note }
    @Environment(\.revisionTap) private var tap
    @State private var frame = CGRect.zero
    @FocusState private var focus: Field?
    @State private var initialField: Field?
    @State private var expected: ReaderRevisionDetails?
    @State private var title = ""
    @State private var note = ""
    @State private var saving = false
    @State private var error: String?

    private var draft: ReaderRevisionDetails { .init(title: title, note: note) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if initialField != nil {
                TextField("版本名称", text: $title)
                    .focused($focus, equals: .title)
                TextField("版本备注", text: $note, axis: .vertical)
                    .lineLimit(1...8)
                    .focused($focus, equals: .note)
                if !draft.isValid {
                    Text("版本名称最多 256 字节，备注最多 2,048 字节。").font(.caption).foregroundStyle(.red)
                }
            } else {
                field(.title, label: details?.customTitle.map { Text(verbatim: $0) } ?? fallback)
                    .help(Text(verbatim: id))
                let savedNote = details?.note ?? ""
                if editable || !savedNote.isEmpty {
                    field(.note, label: savedNote.isEmpty ? Text("版本备注") : Text(verbatim: savedNote))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(saving)
        .onChange(of: initialField) { _, field in focus = field }
        .onChange(of: focus) { previous, current in
            if previous != nil && current == nil { commit() }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .onChange(of: tap) { _, point in
            if let point, focus != nil, !frame.contains(point) { commit() }
        }
        .onSubmit { commit() }
        .onDisappear { commit() }
        #if os(macOS)
        .onExitCommand { cancel() }
        #else
        .onKeyPress(.escape) {
            guard initialField != nil else { return .ignored }
            cancel()
            return .handled
        }
        #endif
    }

    @ViewBuilder
    private func field(_ field: Field, label: Text) -> some View {
        if editable {
            label
                .onTapGesture(count: 2) { edit(field) }
                .accessibilityAction(named: Text(field == .title ? "版本名称" : "版本备注")) { edit(field) }
        } else {
            label
        }
    }

    private func edit(_ field: Field) {
        expected = details
        title = details?.title ?? ""
        note = details?.note ?? ""
        initialField = field
        error = nil
    }

    private func cancel() {
        initialField = nil
        error = nil
    }

    private func commit() {
        guard initialField != nil, !saving else { return }
        let value = draft
        guard value.isValid else { return }
        guard value != (expected ?? .init(title: "", note: "")) else { cancel(); return }
        let original = expected
        initialField = nil
        saving = true
        error = nil
        // Keep the write alive when selection changes remove the editor.
        Task {
            defer { saving = false }
            do { try await save(value, original) }
            catch { self.error = error.localizedDescription }
        }
    }
}
