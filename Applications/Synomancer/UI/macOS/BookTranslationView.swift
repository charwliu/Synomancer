#if os(macOS)
import SwiftUI

struct BookTranslationView: View {
    struct ChatLaunch {
        let title: String?
        let bind: @MainActor () throws -> UUID
        let submitted: @MainActor () -> Void
    }

    let initial: ReaderBook?
    var chat: ChatLaunch?
    var focusedJob: UUID?
    @State private var candidateNote = ""
    @Environment(\.dismiss) private var dismiss
    @State private var store: BookTranslationStore?
    @State private var scope: UUID?
    @State private var books = [ReaderBook]()
    @State private var jobs = [BookTranslation]()
    @State private var selected = ""
    @State private var models = [String]()
    @State private var model = ""
    @State private var glossary = ""
    @State private var busy = false
    @State private var message: String?
    @State private var subscription: UUID?
    @State private var tracking: UUID?
    @State private var progress: BookTranslation?
    @State private var proof: BookTranslation?
    @State private var reading: BookTranslation?
    @State private var rows = [BookTranslation.Block]()
    @State private var issuesOnly = false
    @State private var confirm: BookTranslation?
    @State private var preview: TranslationPreview?
    @State private var compiling = false
    @State private var preparing: Task<Void, Never>?

    private struct TranslationPreview: Identifiable {
        let id = UUID()
        let source: TranslationSource
        let config: BookTranslation.Configuration
        let blocks: [BookTranslation.Block]
        let fromPad: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("整书翻译", systemImage: "character.book.closed").font(.title2.bold())
                if chat == nil {
                    Button("编译 TeX 工程…") { compiling = true }
                        .sheet(isPresented: $compiling) { BookTeXView() }
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("关闭") { dismiss() }
            }
            Text("KernStride 在本机初译，关闭窗口后继续运行。可选 OpenAI 校对，每段外发前单独确认。")
                .foregroundStyle(.secondary)
            if let message { Text(verbatim: message).foregroundStyle(.orange).textSelection(.enabled) }
            if focusedJob == nil {
                GroupBox(chat == nil ? "新建译书" : "从对话启动并跟踪译书") {
                    VStack(alignment: .leading) {
                        Picker("底本", selection: $selected) {
                            if selected.isEmpty { Text(books.isEmpty ? "暂无可用书籍" : "请选择底本").tag("") }
                            ForEach(books) { book in
                                Text(verbatim: "\(book.title) · \(book.author) · \(book.format.rawValue) · \(book.id.prefix(10)) · 第 \(book.generation.number) 代").tag(book.id)
                            }
                        }
                        if !candidateNote.isEmpty { Text(verbatim: candidateNote).font(.callout).foregroundStyle(.secondary) }
                        Picker("本机模型", selection: $model) {
                            if models.isEmpty { Text("未发现 KernStride 模型").tag("") }
                            ForEach(models, id: \.self) { Text(verbatim: $0).tag($0) }
                        }
                        TextField("术语表（可选，每行一条，最多 4096 字节）", text: $glossary, axis: .vertical).lineLimit(1...5)
                        HStack {
                            Button("提取原文并预览") { prepare() }.disabled(glossary.utf8.count > 4096)
                            if chat == nil {
                                Button("接收 iPad 译书请求…") {
                                    let panel = NSOpenPanel()
                                    panel.allowedContentTypes = [.json]
                                    if panel.runModal() == .OK, let url = panel.url { prepare(request: url) }
                                }
                            }
                        }.disabled(model.isEmpty || selected.isEmpty)
                    }.padding(6)
                }.disabled(busy)
            }
            if let progress {
                Text("跟踪中 · 第 \(progress.revision) 条记录 · \(progress.phase.rawValue) · \(progress.completed)/\(progress.total)")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if chat == nil {
                Text("本机任务").font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(jobs) { job in row(job); Divider() }
                    }
                }.disabled(busy)
            }
        }
        .padding(20).frame(width: 660, height: chat == nil ? 570 : nil)
        .sheet(item: $proof, onDismiss: { rows = [] }) { job in
            if let scope { BookProofView(job: job, blocks: rows, scope: scope) }
        }
        .sheet(item: $reading, onDismiss: { rows = [] }) { job in
            VStack(alignment: .leading) {
                Text(verbatim: job.title).font(.headline)
                HStack {
                    Toggle("仅看待核对项", isOn: $issuesOnly)
                    Spacer()
                    Button("关闭") { reading = nil }
                }
                List(issuesOnly ? rows.filter { $0.issue != nil } : rows) { block in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("原书第 \(block.unit + 1) 页或节 · 第 \(block.id + 1) 段").font(.caption)
                        if let scope { TranslationPassageButtons(job: job, blocks: rows, block: block, scope: scope) }
                        if let issue = block.issue { Text(verbatim: issue).foregroundStyle(.orange) }
                        if let bytes = block.structure?.png, let image = NSImage(data: bytes) {
                            Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 220)
                                .accessibilityLabel(Text(verbatim: block.originalText))
                        }
                        Text(verbatim: block.originalText).foregroundStyle(.secondary)
                        Text(verbatim: block.draftText)
                    }.textSelection(.enabled).padding(.vertical, 6)
                }
            }.padding().frame(width: 620, height: 530)
        }
        .sheet(item: $preview) { item in
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: item.source.book.title).font(.headline)
                Text(verbatim: "\(item.source.book.author) · \(item.source.book.format.rawValue) · 第 \(item.config.generation) 代")
                if chat != nil { Text("确认后在本对话跟踪进度。取消跟踪不会停止译书。") }
                Text(verbatim: "修订 " + item.source.document.fingerprint).textSelection(.enabled)
                if item.fromPad {
                    Text("已核对 iPad 底本与段落。使用请求中附带的术语表，译稿需手动导回 iPad。")
                    ScrollView { Text(verbatim: item.config.glossary.isEmpty ? "无术语表" : item.config.glossary) }
                        .frame(maxHeight: 100)
                }
                Text(verbatim: item.config.model + " · 简体中文")
                Text("\(item.blocks.count) 段（含 \(item.blocks.filter { $0.source.isEmpty && $0.issue != nil }.count) 个取文缺项）。将保存在当前账户的本机数据库。")
                Text("仅生成未校对稿。完成后选择目录导出 A4 LaTeX 工程，PDF 待编译。相同配置将定位已有任务，暂停或取消的任务需手动恢复。")
                HStack {
                    Button("返回") { preview = nil }
                    Spacer()
                    Button("确认并启动") { preview = nil; start(item) }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 520)
        }
        .confirmationDialog("取消译书并保留已完成的译段？", isPresented: Binding(get: { confirm != nil },
                            set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm) { job in
            Button("取消译书", role: .destructive) {
                perform { try await BookTranslationWorker.shared.stop(job, cancel: true, store: try await checked()) }
            }
        }
        .task { await monitor() }
        .onDisappear { preparing?.cancel(); detach() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            scope = nil
            preview = nil
            reading = nil
            proof = nil
            rows = []
            jobs = []
            dismiss()
        }
    }

    @ViewBuilder private func row(_ job: BookTranslation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: job.title).bold()
            Text(verbatim: "\(job.id) · \(job.config.model)").font(.caption).textSelection(.enabled)
            ProgressView(value: Double(job.completed), total: Double(max(1, job.total)))
            Text("\(job.phase.rawValue) · 已处理 \(job.completed)/\(job.total) 段 · 待核对 \(job.issues) 项")
            if job.completed > 0 && job.phase != .cancelled {
                Button("另存 iPad 接力文件（含译文和术语表）…") { sendToPad(job) }
            }
            if let reason = job.reason { Text(verbatim: reason).foregroundStyle(.orange) }
            HStack {
                if job.phase == .draft {
                    Button("对照原文与译稿") {
                        perform {
                            let draft = try await validatedDraft(job)
                            rows = draft
                            issuesOnly = false
                            reading = job
                        }
                    }
                    Button("校对与修订") {
                        perform {
                            rows = try await validatedDraft(job)
                            proof = job
                        }
                    }
                    Button("导出未校对 LaTeX 工程") { export(job) }
                } else if job.phase == .running {
                    Button("暂停") { perform { try await BookTranslationWorker.shared.stop(job, cancel: false, store: try await checked()) } }
                } else {
                    Button(job.phase == .cancelled ? "重启并复用已译段落" : "继续或重试") {
                        perform {
                            let db = try await checked()
                            guard let scope else { throw ReaderFailure.cloudAccountChanged }
                            try await BookTranslationWorker.shared.resume(job, scope: scope, store: db)
                        }
                    }
                }
                if job.phase == .running || job.phase == .paused {
                    Button("取消译书", role: .destructive) { confirm = job }
                }
                if tracking == job.id { Button("停止跟踪") { detach() } }
            }
        }
    }

    private func checked() async throws -> BookTranslationStore {
        guard let store, try await ReaderLibrary.shared.researchLocation().scope == scope else { throw ReaderFailure.cloudAccountChanged }
        return store
    }

    private func monitor() async {
        do {
            let location = try await ReaderLibrary.shared.researchLocation()
            scope = location.scope
            let db = try BookTranslationStore(url: location.url)
            store = db
            let snapshot = try await ReaderLibrary.shared.snapshot()
            books = snapshot.books.filter { $0.removedAt == nil && !$0.requiresPassword && $0.pdfEncrypted != true }
            if let chat {
                if let query = chat.title {
                    let matches = books.filter { TranslationIntent.matches($0.title, query: query) }
                    if matches.isEmpty {
                        candidateNote = "未找到《" + query + "》，请手动选择底本。"
                    } else {
                        books = matches
                        if matches.count == 1 { selected = matches[0].id }
                        else { candidateNote = "《" + query + "》有同名版本，请按作者、格式和指纹选择后核对修订。" }
                    }
                } else { candidateNote = "请选择要译成简体中文的书。" }
            } else {
                selected = initial?.id ?? books.first?.id ?? ""
            }
            models = (try? await LocalChatService.shared.models(cache: SpeechCacheAccess.configuration()).map(\.id)) ?? []
            model = models.first ?? ""
            if chat != nil { return }
            while !Task.isCancelled {
                if let subscription, let tracking {
                    let updates = try await db.events(tracking, subscriber: subscription, after: progress?.revision ?? -1)
                    if self.subscription == subscription, let last = updates.last { progress = last }
                }
                let latest = try await db.history()
                _ = try await checked()
                jobs = latest.filter { job in
                    if let focusedJob { return job.id == focusedJob }
                    return initial == nil || job.config.book == selected
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch is CancellationError {} catch { message = error.localizedDescription }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        preparing = Task {
            defer { busy = false }
            do { try await operation() } catch { message = error.localizedDescription }
        }
    }

    private func sendToPad(_ job: BookTranslation) {
        perform {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            guard await panel.begin() == .OK, let folder = panel.url, let scope else { return }
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
            guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
            let payload = try await checked().transfer(job)
            try await source.validate()
            let target = try await payload.write(to: folder)
            message = "已导出第 1–" + String(payload.translations.count) + " 段 · " + target.lastPathComponent
        }
    }

    private func prepare(request: URL? = nil) {
        guard let scope, let book = books.first(where: { $0.id == selected }) else { return }
        perform {
            let source = try await TranslationSource.open(book.id, generation: book.generation.number, scope: scope)
            var packet: TranslationTransfer?
            if let request {
                packet = try await TranslationTransfer.read(request)
                guard packet?.origin == nil else { throw TranslationTransfer.mismatch }
            }
            let config = BookTranslation.Configuration(book: book.id, generation: book.generation.number,
                                                       revision: source.document.key, model: model, glossary: packet?.glossary ?? glossary,
                                                       template: source.document.format == .pdf ? "local-draft-v1" : "linked-v3")
            let blocks = try await source.blocks()
            try Task.checkCancellation()
            try packet?.verify(config, rows: blocks)
            preview = TranslationPreview(source: source, config: config, blocks: blocks, fromPad: packet != nil)
        }
    }

    private func start(_ item: TranslationPreview) {
        detach()
        let subscriber = chat != nil ? item.id : (initial == nil ? UUID() : nil)
        if chat == nil { subscription = subscriber }
        perform {
            let db = try await checked()
            try await item.source.validate()
            try Task.checkCancellation()
            let conversation = try chat?.bind()
            let job = try await db.start(config: item.config, title: item.source.book.title, blocks: item.blocks,
                                         action: item.id, subscriber: subscriber, conversation: conversation)
            if chat == nil, subscriber != nil { tracking = job.id }
            message = "任务 " + job.id.uuidString
            if job.revision == 0 {
                do { try await BookTranslationWorker.shared.resume(job, scope: item.source.scope, store: db) }
                catch {
                    // A concurrent launch may have claimed this execution already.
                    guard try await db.history().contains(where: { $0.id == job.id && $0.revision > 0 }) else { throw error }
                }
            }
            if let chat { chat.submitted(); dismiss() }
        }
    }

    private func detach() {
        if let store, let subscription { Task { try? await store.detach(subscription) } }
        subscription = nil
        tracking = nil
        progress = nil
    }

    private func validatedDraft(_ job: BookTranslation) async throws -> [BookTranslation.Block] {
        guard let scope else { throw ReaderFailure.cloudAccountChanged }
        let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
        guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        let blocks = try await checked().draft(job)
        try await source.validate()
        return blocks
    }

    private func export(_ job: BookTranslation) {
        perform {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            guard await panel.begin() == .OK, let folder = panel.url else { return }
            let blocks = try await validatedDraft(job)
            let target = try BookTranslationExport.publish(job, blocks: blocks, parent: folder)
            message = "已导出 " + target.lastPathComponent + " · PDF 待编译"
        }
    }
}
#endif
