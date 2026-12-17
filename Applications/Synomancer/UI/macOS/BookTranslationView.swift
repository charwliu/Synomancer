#if os(macOS)
import SwiftUI

@MainActor
enum TranslationFolder {
    static func choose(store: BookTranslationStore, scope: UUID, initial: URL?) async throws -> (folder: URL, message: String)? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = initial
        panel.message = "选择翻译工作目录。将当前账户的全部原文、译文和校对稿按章保存为 Markdown，并保留迁移前的数据库备份。"
        panel.prompt = "选择并迁移"
        guard await panel.begin() == .OK, let folder = panel.url else { return nil }
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let bookmark = try ReaderMarkdownWorkspace.makeBookmark(folder)
        var catalogs = [UUID: BookTranslation.Catalog]()
        let jobs = try await store.history()
        for job in jobs {
            try Task.checkCancellation()
            if let source = try? await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope),
               source.document.key == job.config.revision {
                catalogs[job.id] = try? await source.catalog()
            }
        }
        guard try await ReaderLibrary.shared.researchLocation().scope == scope else { throw ReaderFailure.cloudAccountChanged }
        let count = try await store.migrate(to: folder, bookmark: bookmark, catalogs: catalogs)
        return (folder, "已设置翻译工作目录，新增迁移并校验 \(count) 个任务。")
    }

    static func launchIfRequested() async {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "--choose-translation-workspace"), index + 1 < args.count else { return }
        let alert = NSAlert()
        do {
            let location = try await ReaderLibrary.shared.researchLocation()
            let store = try BookTranslationStore(url: location.url)
            let initial = URL(fileURLWithPath: args[index + 1], isDirectory: true)
            NSApp.activate(ignoringOtherApps: true)
            guard let result = try await choose(store: store, scope: location.scope, initial: initial) else { return }
            alert.messageText = result.message
            alert.informativeText = result.folder.path
        } catch {
            alert.messageText = "迁移未完成，原数据已保留。"
            alert.informativeText = error.localizedDescription
        }
        alert.runModal()
    }
}

struct TranslationSteps: View {
    let job: BookTranslation
    let store: BookTranslationStore
    @State private var events = [BookTranslation.Milestone]()

    var body: some View {
        VStack(alignment: .leading) {
            if let step = events.last {
                Text(verbatim: step.message).font(.callout)
                if let path = step.path { Text(verbatim: path).font(.caption).textSelection(.enabled) }
                DisclosureGroup("校对与交付记录") {
                    ForEach(events.indices, id: \.self) { i in
                        let item = events[i]
                        Text(verbatim: [item.message, item.manuscript, item.project, item.pdf, item.path]
                            .compactMap { $0 }.joined(separator: "\n")).font(.caption).textSelection(.enabled)
                    }
                }
            }
        }.task(id: job.id) {
            events = []
            var cursor = 0
            do {
                while !Task.isCancelled {
                    let updates = try await store.steps(job.id, after: cursor)
                    try Task.checkCancellation()
                    if let last = updates.last {
                        cursor = last.0
                        events.append(contentsOf: updates.map { $0.1 })
                    }
                    if updates.count < 100 { try await Task.sleep(for: .seconds(2)) }
                }
            } catch {}
        }
    }
}

struct BookTranslationView: View {
    struct ChatLaunch {
        let title: String?
        let bind: @MainActor () throws -> UUID
        let submitted: @MainActor () -> Void
    }

    let initial: ReaderBook?
    var chat: ChatLaunch?
    var focusedJob: UUID?
    var onClose: (() -> Void)?

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    @State private var candidateNote = ""
    @Environment(\.dismiss) private var dismiss
    @State private var workspace: URL?
    @State private var store: BookTranslationStore?
    @State private var scope: UUID?
    @State private var books = [ReaderBook]()
    @State private var jobs = [BookTranslation]()
    @State private var selected = ""
    @State private var models = [String]()
    @State private var model = ""
    @State private var glossary = ""
    @State private var changingTerms: BookTranslation?
    @State private var nextTerms = ""
    @State private var busy = false
    @State private var message: String?
    @State private var subscription: UUID?
    @State private var tracking: UUID?
    @State private var progress: BookTranslation?
    @State private var proof: BookTranslation?
    @State private var reading: BookTranslation?
    @State private var rows = [BookTranslation.Block]()
    @State private var confirm: BookTranslation?
    @State private var rebuild: BookTranslation?
    @State private var refreshed = UUID()
    @State private var preview: TranslationPreview?
    @State private var compiling = false
    @State private var destination: URL?
    @State private var requirePDF = true
    @State private var spacious = false
    @State private var proofChoices = [ResearchRemote.Option]()
    @State private var service = ""
    @State private var wholeBook = true
    @State private var preparing: Task<Void, Never>?

    private struct TranslationPreview: Identifiable {
        let id = UUID()
        let source: TranslationSource
        let config: BookTranslation.Configuration
        let blocks: [BookTranslation.Block]
        let fromPad: Bool
        var revisionPlan: BookTranslation.RevisionPlan?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("整书翻译", systemImage: "character.book.closed").font(.title2.bold())
                if chat == nil && onClose == nil {
                    Button("编译 TeX 工程…") { compiling = true }
                        .sheet(isPresented: $compiling) { BookTeXView() }
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("关闭") { close() }.disabled(busy)
            }
            if focusedJob == nil {
                Text("KernStride 在本机按章翻译，长章自动分批。关闭面板后继续运行。可选 OpenAI 校对，按段或按预览范围授权外发。")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(workspace == nil ? "选择 Markdown 工作目录并迁移…" : "重新授权工作目录…") {
                    perform {
                        guard let scope, let result = try await TranslationFolder.choose(store: checked(), scope: scope, initial: workspace) else { return }
                        workspace = result.folder
                        message = result.message
                    }
                }.disabled(busy || store == nil)
                if let workspace {
                    Text(verbatim: workspace.path).lineLimit(1).truncationMode(.middle).help(workspace.path)
                    Button("打开目录") {
                        let access = workspace.startAccessingSecurityScopedResource()
                        defer { if access { workspace.stopAccessingSecurityScopedResource() } }
                        NSWorkspace.shared.open(workspace)
                    }
                }
            }.font(.callout)
            if let message { Text(verbatim: message).foregroundStyle(.orange).textSelection(.enabled) }
            if let preview, onClose != nil {
                confirmation(preview)
            } else if focusedJob == nil {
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
                        TextField("术语表（每行原词=译词，最多 4096 字节）", text: $glossary, axis: .vertical).lineLimit(1...5)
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
            if focusedJob != nil, onClose != nil {
                ForEach(jobs) { job in row(job) }
            } else if chat == nil {
                Text("本机任务").font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(jobs) { job in row(job); Divider() }
                    }
                }.disabled(busy)
            }
        }
        .padding(onClose == nil ? 20 : 10).frame(width: onClose == nil ? 660 : nil, height: onClose == nil && chat == nil ? 570 : nil)
        .sheet(item: $changingTerms) { job in
            VStack(alignment: .leading) {
                Text("术语新版本").font(.headline)
                Text("旧任务和人工修订保留。只重译命中段落并续译未完成部分。非「原词=译词」变更将核对全书。相同配置会定位已有版本。")
                TextEditor(text: $nextTerms)
                HStack {
                    Button("取消") { changingTerms = nil }
                    Button("预览受影响段落") {
                        changingTerms = nil
                        previewTerms(job, nextTerms)
                    }.disabled(nextTerms == job.config.glossary || nextTerms.utf8.count > 4096)
                }
            }.padding().frame(width: 520, height: 360)
        }
        .sheet(item: $proof, onDismiss: { rows = [] }) { job in
            if let scope { BookProofView(job: job, blocks: rows, scope: scope) }
        }
        .sheet(item: $reading, onDismiss: { rows = [] }) { job in
            if let scope { TranslationCoverageView(job: job, blocks: rows, scope: scope) }
        }
        .sheet(item: Binding(get: { onClose == nil ? preview : nil }, set: { preview = $0 })) { item in
            ScrollView { confirmation(item).padding(20) }.frame(width: 560, height: 560)
        }
        .confirmationDialog("取消译书并保留已完成的译段？", isPresented: Binding(get: { confirm != nil },
                            set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm) { job in
            Button("取消译书", role: .destructive) {
                perform { try await BookTranslationWorker.shared.stop(job, cancel: true, store: try await checked()) }
            }
        }
        .confirmationDialog("删除已提取的原文并重新提取？", isPresented: Binding(get: { rebuild != nil },
                            set: { if !$0 { rebuild = nil } }), titleVisibility: .visible, presenting: rebuild) { job in
            Button("删除并重新提取", role: .destructive) { reextract(job) }
            Button("取消", role: .cancel) {}
        } message: { job in
            Text("《\(job.title)》· 已处理 \(job.completed)/\(job.total) 段。新原文校验通过后才替换旧原文。若段落或结构变化，将保留旧任务并另建任务。底本、译稿和校对稿不会被删除。")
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
            close()
        }
    }

    private func confirmation(_ item: TranslationPreview) -> some View {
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
            Text(verbatim: item.config.model + " · 简体中文 · " + item.config.template)
            if let plan = item.revisionPlan {
                let affected = plan.affected.map { $0 + 1 }
                Text("可复用 \(plan.reuse.count) 段，其中保护人工或外部修订 \(plan.protected.count) 段。")
                Text("旧版未记录初译摘要的外部编辑请先保存到校对稿。原任务独立保留。").font(.caption)
                Text("变更术语命中 \(affected.count) 段，列出前 30 个段号")
                Text(verbatim: affected.prefix(30).map(String.init).joined(separator: "、"))
            }
            if !item.fromPad, !item.config.glossary.isEmpty {
                ScrollView { Text(verbatim: item.config.glossary) }.frame(maxHeight: 90)
            }
            Text("\(item.blocks.count) 段（含 \(item.blocks.filter { $0.source.isEmpty && $0.issue != nil }.count) 个取文缺项）。")
            Text(verbatim: workspace.map { "Markdown 工作目录 " + $0.path } ?? "将保存在当前账户的本机数据库。")
            Toggle("A4 宽行距校阅模板（关闭使用标准模板）", isOn: $spacious)
            Picker("校对计划", selection: $service) {
                Text("仅本机初译").tag("")
                ForEach(proofChoices) { choice in
                    Text(verbatim: choice.service.name + " · " + choice.model).tag(choice.id)
                }
            }
            if let choice = proofChoices.first(where: { $0.id == service }) {
                Text(verbatim: choice.endpoint.absoluteString).font(.caption)
                Toggle("预选全书待校对段落（关闭则逐段）", isOn: $wholeBook)
                Text("校对需另行预览并批准。审核后在任务中确认交付。").font(.caption)
            }
            HStack {
                Button("选择交付目录…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK { destination = panel.url }
                }
                if destination != nil {
                    Toggle("自动编译 A4 PDF", isOn: $requirePDF)
                    Button("取消交付") { destination = nil }
                }
            }
            Text(verbatim: destination?.path ?? "仅保存译稿，可稍后手动导出。").textSelection(.enabled)
            Text("相同配置定位已有任务。暂停、取消或编译失败需手动重试。").font(.caption)
            HStack {
                Button("返回") { preview = nil }
                Spacer()
                Button("确认并启动") { preview = nil; start(item) }.buttonStyle(.borderedProminent)
            }
        }
    }

    @ViewBuilder private func row(_ job: BookTranslation) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: job.title).bold()
            Text(verbatim: "\(job.id) · \(job.config.model)").font(.caption).textSelection(.enabled)
            ProgressView(value: Double(job.completed), total: Double(max(1, job.total)))
            Text("\(job.phase.rawValue) · 已处理 \(job.completed)/\(job.total) 段 · 逐段提示 \(job.issues) 项")
            if chat == nil {
                Button("修改术语并另建版本…") {
                    nextTerms = job.config.glossary
                    changingTerms = job
                }
            }
            if job.phase == .draft, let store, let scope {
                TranslationSteps(job: job, store: store)
                if let plan = job.config.plan, let path = plan.folder {
                    Text(verbatim: path).font(.caption).textSelection(.enabled)
                    HStack {
                        Button(plan.pdf ? "交付当前稿并编译 PDF" : "交付当前 TeX 工程") {
                            perform { try await BookTranslationWorker.shared.deliver(job, scope: scope, store: store) }
                        }
                        if plan.pdf {
                            Button("接受仅交付 TeX") {
                                perform { try await BookTranslationWorker.shared.deliver(job, scope: scope, store: store, texOnly: true) }
                            }
                        }
                    }
                    Text("使用当前修订，未确认段落标为待核对。重编另存新目录。").font(.caption)
                }
            }
            if let execution = job.execution { LiveTranslationStatus(execution: execution).id(execution) }
            if job.completed > 0 && job.phase != .cancelled {
                Button("另存 iPad 接力文件（含译文和术语表）…") { sendToPad(job) }
            }
            if workspace != nil {
                Button("删除并重新提取原文…") { rebuild = job }
                    .disabled(busy || job.phase == .running)
                    .help(job.phase == .running ? "请先暂停翻译。" : "从书库底本重建当前任务的原文目录。")
            }
            if let reason = job.reason { Text(verbatim: reason).foregroundStyle(.orange) }
            if job.completed > 0, let store, let scope {
                TranslationDraftReader(job: job, store: store, scope: scope).id(refreshed)
            }
            let layout = onClose == nil ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
            layout {
                if job.phase == .draft {
                    Button("对照与全书核对") {
                        perform {
                            let draft = try await validatedDraft(job)
                            rows = draft.rows
                            reading = job
                        }
                    }
                    Button("校对与修订") {
                        perform {
                            rows = try await validatedDraft(job).rows
                            proof = job
                        }
                    }
                    Button("另存未校对 LaTeX 工程") { export(job) }
                    BookCloudButton(filename: "Translation-\(job.id).zip") {
                        let draft = try await validatedDraft(job)
                        return try await draft.source.cloudPackage(job, blocks: draft.rows)
                    }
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
            proofChoices = (try? ResearchRemote.choices()) ?? []
            let db = try BookTranslationStore(url: location.url)
            store = db
            workspace = try? await db.workspace()
            let snapshot = try await ReaderLibrary.shared.snapshot()
            books = snapshot.books.filter { $0.removedAt == nil && !$0.requiresPassword && $0.pdfEncrypted != true }
            if let chat {
                if let initial {
                    books = books.filter { $0.id == initial.id && $0.generation == initial.generation }
                    selected = books.first?.id ?? ""
                } else if let query = chat.title {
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
            if focusedJob == nil {
                models = (try? await LocalChatService.shared.models(cache: SpeechCacheAccess.configuration()).map(\.id)) ?? []
                model = models.first ?? ""
            }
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

    private func reextract(_ job: BookTranslation) {
        perform {
            guard let scope else { throw ReaderFailure.cloudAccountChanged }
            let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
            guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
            let blocks = try await source.blocks()
            let catalog = try await source.catalog()
            try await source.validate()
            try Task.checkCancellation()
            let template = source.document.format == .pdf ? "pdf-layout-v1" : (source.document.format == .epub ? "epub-v5" : "tables-v4")
            message = try await checked().reextract(job, blocks: blocks, catalog: catalog, template: template, action: UUID())
            refreshed = UUID()
        }
    }

    private func previewTerms(_ job: BookTranslation, _ terms: String) {
        guard let scope else { return }
        perform {
            let old = job.config
            let source = try await TranslationSource.open(old.book, generation: old.generation, scope: scope)
            guard source.document.key == old.revision else { throw ReaderFailure.externalBookChanged }
            let blocks = try await source.blocks()
            let plan = try await checked().plan(parent: job.id, count: job.completed, terms: terms, blocks: blocks, scope: scope)
            let config = BookTranslation.Configuration(book: old.book, generation: old.generation,
                revision: old.revision, model: old.model, glossary: terms, target: old.target, template: old.template,
                extraction: old.extraction, fork: plan.fork)
            preview = TranslationPreview(source: source, config: config, blocks: blocks, fromPad: false, revisionPlan: plan)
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
                                                       template: source.document.format == .pdf ? "pdf-layout-v1" : (source.document.format == .epub ? "epub-v5" : "tables-v4"))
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
            let catalog = try await item.source.catalog()
            let conversation = try chat?.bind()
            var config = item.config
            config.spacious = spacious ? true : nil
            let option = proofChoices.first { $0.id == service }
            if let option { try BookProofRemote.check(BookProofRemote.target(option)) }
            if option != nil || destination != nil {
                config.plan = .init(folder: destination?.standardizedFileURL.path, pdf: destination != nil && requirePDF,
                                    proofService: option?.id, endpoint: option?.endpoint, wholeBook: option != nil && wholeBook)
            }
            let bookmark = try destination.map { try ReaderMarkdownWorkspace.makeBookmark($0) }
            let job = try await db.start(config: config, title: item.source.book.title, blocks: item.blocks,
                                         action: item.id, subscriber: subscriber, conversation: conversation, catalog: catalog, bookmark: bookmark)
            if chat == nil, subscriber != nil { tracking = job.id }
            message = "任务 " + job.id.uuidString
            if job.revision == 0 {
                do { try await BookTranslationWorker.shared.resume(job, scope: item.source.scope, store: db) }
                catch {
                    // A concurrent launch may have claimed this execution already.
                    guard try await db.history().contains(where: { $0.id == job.id && $0.revision > 0 }) else { throw error }
                }
            }
            if let chat { chat.submitted(); close() }
        }
    }

    private func detach() {
        if let store, let subscription { Task { try? await store.detach(subscription) } }
        subscription = nil
        tracking = nil
        progress = nil
    }

    private func validatedDraft(_ job: BookTranslation) async throws -> (rows: [BookTranslation.Block], source: TranslationSource) {
        guard let scope else { throw ReaderFailure.cloudAccountChanged }
        let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
        guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        let blocks = try await checked().draft(job)
        try await source.validate()
        return (blocks, source)
    }

    private func export(_ job: BookTranslation) {
        perform {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            guard await panel.begin() == .OK, let folder = panel.url else { return }
            let draft = try await validatedDraft(job)
            let target = try await draft.source.export(job, blocks: draft.rows, parent: folder)
            message = "已导出 " + target.lastPathComponent + " · PDF 待编译"
        }
    }
}

struct LiveTranslationStatus: View {
    let execution: UUID
    @State private var status: String?

    var body: some View {
        Text(verbatim: status ?? "正在准备章节…")
            .font(.caption).foregroundStyle(.secondary)
            .task(id: execution) {
                while !Task.isCancelled {
                    status = await BookTranslationWorker.shared.status(execution)
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

struct TranslationDraftReader: View {
    let job: BookTranslation
    let store: BookTranslationStore
    let scope: UUID
    @State private var expanded = false
    @State private var reload = UUID()
    @State private var rows = [BookTranslation.Block]()
    @State private var error: String?
    @State private var original = false

    var body: some View {
        DisclosureGroup("查看译稿", isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("对照原文", isOn: $original).toggleStyle(.checkbox)
                    if let error { Text(verbatim: error).foregroundStyle(.orange) }
                    ScrollViewReader { proxy in
                        HStack {
                            Button("重新读取") { rows = []; reload = UUID() }
                            Button("开头") { proxy.scrollTo(rows.first?.id ?? 0, anchor: .top) }
                            Button("最新译段") { proxy.scrollTo(rows.last?.id ?? 0, anchor: .bottom) }
                            Spacer()
                            Text("已保存 \(rows.count) 段").foregroundStyle(.secondary)
                        }.font(.caption)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(rows) { row in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("第 \(row.id + 1) 段").font(.caption).foregroundStyle(.secondary)
                                        if original && !row.fixed {
                                            Text(verbatim: row.source).foregroundStyle(.secondary)
                                        }
                                        Text(verbatim: row.fixed ? row.originalText : row.draftText)
                                        if let issue = row.issue { Text(verbatim: issue).font(.caption).foregroundStyle(.orange) }
                                    }.id(row.id)
                                }
                            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(height: 210)
                    }
                }
                .task(id: "\(job.completed)-\(reload)") {
                    do {
                        let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
                        guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
                        let next = try await store.translatedRows(job, from: rows.count)
                        try await source.validate()
                        try Task.checkCancellation()
                        rows.append(contentsOf: next)
                        error = nil
                    } catch {
                        guard !Task.isCancelled else { return }
                        rows = []
                        self.error = error.localizedDescription
                    }
                }
                .onDisappear { rows = [] }
            }
        }
    }
}
#endif
