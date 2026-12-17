#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import QuickLook

struct PadTranslationView: View {
    let book: ReaderBook
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var scope: UUID?
    @State private var store: BookTranslationStore?
    @State private var jobs = [BookTranslation]()
    @State private var glossary = ""
    @State private var operation: Task<Void, Never>?
    @State private var message = ""
    @State private var selection: BookTranslation?
    @State private var folderPicker = false
    @State private var choosingPDF = false
    @State private var openedPDF: URL?
    @State private var leasedPDF: URL?
    @State private var filePicker = false
    @State private var preview: Preview?
    @State private var cancelling: BookTranslation?
    @State private var proof: BookTranslation?
    @State private var reading: BookTranslation?
    @State private var rows = [BookTranslation.Block]()

    private enum Preview: Identifiable {
        case start(UUID, TranslationSource, BookTranslation.Configuration, [BookTranslation.Block])
        case receive(BookTranslation, TranslationTransfer)
        var id: UUID {
            switch self {
            case .start(let id, _, _, _): id
            case .receive(let job, _): job.id
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("建立本机任务") {
                    Text(verbatim: book.title).font(.headline)
                    Text("iPad 提取原文，Mac 上的 KernStride 执行翻译。两端需有相同底本。通过「文件」手动交换请求和译稿，不会自动上传。")
                    TextField("术语表（每行原词=译词）", text: $glossary, axis: .vertical).lineLimit(1...5)
                    Button("提取原文并预览") { perform { try await prepare() } }
                        .disabled(store == nil || glossary.utf8.count > 4096)
                    if glossary.utf8.count > 4096 { Text("术语表最多 4096 字节。").foregroundStyle(.orange) }
                }
                Section("此书的本机任务") {
                    if jobs.isEmpty { Text("尚无任务").foregroundStyle(.secondary) }
                    ForEach(jobs) { job in jobRow(job) }
                }
            }
            .disabled(operation != nil)
            .safeAreaInset(edge: .bottom) {
                if !message.isEmpty || operation != nil {
                    HStack {
                        if let operation {
                            ProgressView()
                            Button("停止当前操作") { operation.cancel() }
                        }
                        Text(verbatim: message).textSelection(.enabled)
                    }.padding().frame(maxWidth: .infinity).background(.regularMaterial)
                }
            }
            .navigationTitle("译成中文书")
            .toolbar { Button("关闭") { operation?.cancel(); dismiss() } }
            .refreshable { do { try await refresh() } catch { message = error.localizedDescription } }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            do {
                let location = try await ReaderLibrary.shared.researchLocation()
                guard scope == nil || location.scope == scope else { dismiss(); return }
                scope = location.scope
                store = try BookTranslationStore(url: location.url)
                try await refresh()
            } catch is CancellationError {} catch { message = error.localizedDescription }
        }
        .onChange(of: phase) { if phase == .background { operation?.cancel() } }
        .onDisappear { operation?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            operation?.cancel()
            scope = nil
            store = nil
            preview = nil
            jobs = []
            rows = []
            dismiss()
        }
        .sheet(item: $preview) { item in confirmation(item) }
        .fullScreenCover(item: $proof, onDismiss: { rows = [] }) { job in
            if let scope, !rows.isEmpty { BookProofView(job: job, blocks: rows, scope: scope) }
        }
        .sheet(item: $reading, onDismiss: { rows = [] }) { job in
            if let scope { TranslationCoverageView(job: job, blocks: rows, scope: scope) }
        }
        .fileImporter(isPresented: $choosingPDF, allowedContentTypes: [.pdf]) { result in
            guard let job = selection else { return }
            perform {
                let url = try result.get()
                guard url.startAccessingSecurityScopedResource() else { throw TranslationFailure("PDF 未获授权。") }
                do {
                    if let hash = job.deliveredPDF { try await TranslationTransfer.checkPDF(url, digest: hash) }
                    _ = try await source(job)
                    try Task.checkCancellation()
                    leasedPDF = url
                    openedPDF = url
                } catch { url.stopAccessingSecurityScopedResource(); throw error }
            }
        }
        .quickLookPreview($openedPDF)
        .onChange(of: openedPDF) {
            if openedPDF == nil { leasedPDF?.stopAccessingSecurityScopedResource(); leasedPDF = nil }
        }
        .onDisappear { leasedPDF?.stopAccessingSecurityScopedResource(); leasedPDF = nil }
        .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder]) { result in
            guard let job = selection else { return }
            perform { try await export(job, to: result.get()) }
        }
        .fileImporter(isPresented: $filePicker, allowedContentTypes: [.json]) { result in
            guard let job = selection else { return }
            perform {
                let packet = try await TranslationTransfer.read(result.get())
                guard packet.origin != nil else { throw TranslationTransfer.mismatch }
                _ = try await source(job)
                preview = .receive(job, packet)
            }
        }
        .confirmationDialog("取消本机接收？已接收译段将保留，Mac 任务继续独立运行。",
                            isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }),
                            titleVisibility: .visible, presenting: cancelling) { job in
            Button("取消任务", role: .destructive) {
                perform { _ = try await checked().stop(job, cancel: true) }
            }
        }
    }

    private func jobRow(_ job: BookTranslation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: job.id.uuidString).font(.caption).textSelection(.enabled)
            Text(verbatim: job.config.glossary.isEmpty ? "无术语表" : job.config.glossary).lineLimit(2)
            if let origin = job.origin { Text(verbatim: origin.model) }
            ProgressView(value: Double(job.completed), total: Double(max(job.total, 1)))
            Text("\(job.phase == .paused ? "等待 Mac 译稿" : job.phase.rawValue) · \(job.completed)/\(job.total) 段 · 逐段提示 \(job.issues) 项")
            if job.phase == .draft {
                Button("对照与全书核对") {
                    perform {
                        let input = try await source(job)
                        let draft = try await checked().draft(job)
                        try await input.validate()
                        rows = draft
                        reading = job
                    }
                }
                Button("OpenAI 校对、人工修订与导出…") {
                    perform {
                        let input = try await source(job)
                        let draft = try await checked().draft(job)
                        try await input.validate()
                        rows = draft
                        proof = job
                    }
                }
                Button(job.deliveredPDF == nil ? "打开 PDF…（无交付摘要）" : "核验并打开 Mac 交付的 PDF…") {
                    selection = job
                    choosingPDF = true
                }
                Button("另存未校对 LaTeX 工程…") { selection = job; folderPicker = true }
                BookCloudButton(filename: "Translation-\(job.id).zip") {
                    let input = try await source(job)
                    let blocks = try await checked().draft(job)
                    return try await input.cloudPackage(job, blocks: blocks)
                }
            } else if job.phase == .cancelled {
                Button("恢复接收并保留进度") {
                    perform {
                        _ = try await source(job)
                        _ = try await checked().restartReceiver(job)
                    }
                }
            } else {
                Button("导出请求（含术语表和底本摘要）…") { selection = job; folderPicker = true }
                Button("接收或续接 Mac 译稿…") { selection = job; filePicker = true }
                Button("取消任务", role: .destructive) { cancelling = job }
            }
        }.buttonStyle(.borderless).padding(.vertical, 6)
    }

    private func confirmation(_ item: Preview) -> some View {
        NavigationStack {
            List {
                Text(verbatim: book.title).font(.headline)
                switch item {
                case let .start(action, input, config, blocks):
                    Text(verbatim: input.document.fingerprint).font(.caption)
                    Text("简体中文 · 共 \(blocks.count) 段，含 \(blocks.filter { $0.source.isEmpty && $0.issue != nil }.count) 个取文缺项。相同配置复用已有任务。")
                    Text("建立任务后导出请求，在 Mac 的译书任务中选择同一本书和本机模型，点击「接收 iPad 译书请求」。")
                    Button("确认并建立任务") {
                        preview = nil
                        perform {
                            try await input.validate()
                            let job = try await checked().start(config: config, title: book.title, blocks: blocks, action: action)
                            message = "任务 " + job.id.uuidString
                        }
                    }
                case let .receive(job, packet):
                    Text(verbatim: "文件声明的模型 · " + (packet.origin?.model ?? ""))
                    Text(verbatim: "Mac 任务 · " + (packet.origin?.job.uuidString ?? ""))
                    Text("本机已有 \(job.completed) 段，文件含前 \(packet.translations.count) 段。只追加通过核对的新译段。文件未签名，请确认来源可信。")
                    if packet.deliveredPDF != nil { Text("附带 Mac 交付 PDF 的摘要，打开时需选择匹配的文件。") }
                    if let sample = packet.translations.dropFirst(job.completed).compactMap({ $0 }).first {
                        Text(verbatim: String(sample.prefix(300))).foregroundStyle(.secondary)
                    }
                    Button("核对并接收") {
                        preview = nil
                        perform {
                            let input = try await source(job)
                            try await input.validate()
                            let updated = try await checked().receive(packet, for: job)
                            message = "已接收 \(updated.completed)/\(updated.total) 段"
                        }
                    }
                }
            }.navigationTitle("确认译书任务").toolbar { Button("返回") { preview = nil } }
        }
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        message = ""
        operation = Task {
            defer { operation = nil }
            do { try await work() }
            catch is CancellationError { message = "操作已停止，请核对本机进度。" }
            catch { message = error.localizedDescription }
            do { try await refresh() } catch is CancellationError {} catch { message = error.localizedDescription }
        }
    }

    private func checked() async throws -> BookTranslationStore {
        try Task.checkCancellation()
        guard let store, let scope, try await ReaderLibrary.shared.researchLocation().scope == scope else {
            throw ReaderFailure.cloudAccountChanged
        }
        return store
    }

    private func refresh() async throws {
        let list = try await checked().history()
        _ = try await checked()
        jobs = list.filter { $0.config.book == book.id && $0.config.generation == book.generation.number &&
            $0.config.model == TranslationTransfer.receiver }
    }

    private func prepare() async throws {
        guard let scope else { throw ReaderFailure.cloudAccountChanged }
        let input = try await TranslationSource.open(book.id, generation: book.generation.number, scope: scope)
        let config = BookTranslation.Configuration(book: book.id, generation: book.generation.number,
            revision: input.document.key, model: TranslationTransfer.receiver, glossary: glossary,
            template: input.document.format == .pdf ? "pdf-layout-v1" : (input.document.format == .epub ? "epub-v5" : "tables-v4"))
        let blocks = try await input.blocks()
        _ = try await checked()
        preview = .start(UUID(), input, config, blocks)
    }

    private func source(_ job: BookTranslation) async throws -> TranslationSource {
        guard let scope else { throw ReaderFailure.cloudAccountChanged }
        let input = try await TranslationSource.open(book.id, generation: job.config.generation, scope: scope)
        guard input.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        return input
    }

    private func export(_ job: BookTranslation, to folder: URL) async throws {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let input = try await source(job)
        let url: URL
        if job.phase == .draft {
            let blocks = try await checked().draft(job)
            try await input.validate()
            url = try await input.export(job, blocks: blocks, parent: folder)
        } else {
            let packet = try await checked().transfer(job)
            try await input.validate()
            url = try await packet.write(to: folder)
        }
        message = "已导出 " + url.lastPathComponent
    }
}
#endif
