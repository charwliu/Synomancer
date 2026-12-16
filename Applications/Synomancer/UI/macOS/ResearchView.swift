#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

struct ResearchView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store: ResearchStore?
    @State private var scope: UUID?
    @State private var runs: [ResearchRun] = []
    @State private var selected: UUID?
    @State private var browsing = false
    @State private var goal = ""
    @State private var acceptance = ""
    @State private var sources = [ResearchRun.Source()]
    @State private var models: [String] = []
    @State private var model = ""
    @State private var budget = 12
    @State private var answer = ""
    @State private var work: Task<Void, Never>?
    @State private var cancelRequested = false
    @State private var deleting: ResearchRun?
    @State private var feedback: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("离线研究", systemImage: "doc.text.magnifyingglass").font(.headline)
                Spacer()
                Button("刷新", systemImage: "arrow.clockwise") { launch { try await reload() } }.disabled(work != nil)
                Button("关闭") { dismiss() }.disabled(work != nil)
            }.padding()
            Divider()
            HStack(spacing: 0) {
                VStack {
                    Button("新建研究", systemImage: "plus") { selected = nil }.padding(.top)
                    List(runs, selection: $selected) { run in
                        VStack(alignment: .leading) {
                            Text(run.goal).lineLimit(2)
                            Text(run.phase.rawValue).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4).tag(run.id)
                    }
                }.frame(width: 205).disabled(work != nil)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let run = runs.first(where: { $0.id == selected }) {
                            detail(run)
                        } else {
                            creation
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
                }
            }
        }
        .frame(minWidth: 800, idealWidth: 900, minHeight: 560, idealHeight: 660)
        .sheet(isPresented: $browsing) {
            if let scope { ResearchKnowledgeView(scope: scope, sources: $sources) }
        }
        .interactiveDismissDisabled(work != nil)
        .onChange(of: selected) { answer = "" }
        .onAppear { launch { try await reload() } }
        .onDisappear { work?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            work?.cancel()
            runs = []
            store = nil
            scope = nil
            dismiss()
        }
        .confirmationDialog("删除任务和本机资料快照？已保存的笔记和导出文件将保留。",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { run in
            Button("删除", role: .destructive) {
                launch {
                    let db = try await checkedStore()
                    try await db.delete(run)
                    runs.removeAll { $0.id == run.id }
                    selected = nil
                }
            }
        }
        .alert("离线研究", isPresented: Binding(get: { feedback != nil }, set: { if !$0 { feedback = nil } })) {
            Button("好") { feedback = nil }
        } message: { Text(feedback ?? "") }
    }

    private var creation: some View {
        Group {
            Text("新建研究").font(.title2.bold())
            Text("仅使用本机 KernStride。任务和资料快照保存在本机当前账户。请仅粘贴获准留存的普通文本，不要包含私密笔记或受限文档。")
                .foregroundStyle(.secondary)
            TextField("研究目标", text: $goal, axis: .vertical)
            TextField("验收条件，例如比较结论并列出证据缺口", text: $acceptance, axis: .vertical)
            Picker("本地模型", selection: $model) {
                if models.isEmpty { Text("未发现模型").tag("") }
                ForEach(models, id: \.self) { Text($0).tag($0) }
            }
            Stepper("最多 \(budget) 轮 · 每份资料取证一轮，组稿和核验各一轮", value: $budget, in: 3...100)
            Button("从知识库检索书籍和笔记", systemImage: "books.vertical") { browsing = true }
                .disabled(scope == nil)
            ForEach($sources) { $source in
                GroupBox {
                    VStack(alignment: .leading) {
                        HStack {
                            if source.reference != nil {
                                Label(source.title, systemImage: "link").lineLimit(2)
                                Spacer()
                            } else { TextField("来源名称与版本", text: $source.title) }
                            Button("移除", systemImage: "trash") {
                                let id = source.id
                                sources.removeAll { $0.id == id }
                                if sources.isEmpty { sources = [.init()] }
                            }
                                .disabled(sources.count == 1 && source.reference == nil)
                        }
                        if source.reference != nil {
                            Text(verbatim: source.text).textSelection(.enabled)
                        } else { TextEditor(text: $source.text).font(.body).frame(minHeight: 100) }
                        Text("\(source.text.utf8.count) / 24,000 字节").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button("添加来源", systemImage: "plus") { sources.append(.init()) }.disabled(sources.count >= 8)
                Spacer()
                Button("创建并开始") {
                    launch {
                        let db = try await checkedStore()
                        let run = try ResearchRun(goal: goal, acceptance: acceptance, sources: sources,
                                                  model: model, budget: budget)
                        try await validate(run)
                        try await db.create(run)
                        runs.insert(run, at: 0)
                        selected = run.id
                        goal = ""
                        acceptance = ""
                        sources = [.init()]
                        try await drive(run)
                    }
                }.buttonStyle(.borderedProminent).disabled(model.isEmpty || store == nil)
            }
        }.disabled(work != nil)
    }

    @ViewBuilder private func detail(_ run: ResearchRun) -> some View {
        Text(run.goal).font(.title2.bold())
        Text(run.acceptance)
        Text(run.model).foregroundStyle(.secondary)
        HStack {
            if run.attempt != nil { ProgressView().controlSize(.small) }
            Text(run.phase.rawValue).bold()
            Spacer()
            Text("\(run.rounds)/\(run.budget) 轮 · \(Int(run.activeSeconds)) 秒 · 已记录 \(run.tokens) tokens").monospacedDigit()
        }
        if let reason = run.reason { Text(reason).foregroundStyle(.orange) }
        if let question = run.question {
            Text(question.text).bold()
            TextField("补充信息", text: $answer, axis: .vertical)
            Button("回答并继续") { change(run, .answer(question.id, answer)) }
                .disabled(work != nil || answer.isEmpty)
        }
        controls(run)
        if run.terminal {
            Button("删除任务", role: .destructive) { deleting = run }.disabled(work != nil)
        }
        if !run.answers.isEmpty { Text(run.answers.joined(separator: "\n")) }
        if !run.evidence.isEmpty {
            Divider()
            Text(run.phase == .done ? "研究简报" : "研究草稿").font(.headline)
            Text(verbatim: run.markdown).textSelection(.enabled)
            if let review = run.review {
                DisclosureGroup("模型核验 · 第 \(review.round) 轮") {
                    ForEach(run.claims.indices, id: \.self) { i in
                        if review.verdicts.indices.contains(i) {
                            Text("\(run.claims[i].text)\n\(run.claims[i].kind.rawValue) → \(review.verdicts[i])")
                                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
                        }
                    }
                }
            }
        }
        DisclosureGroup("资料快照") {
            ForEach(run.sources) { source in
                DisclosureGroup(source.title) { Text(verbatim: source.text).textSelection(.enabled) }
            }
        }
        DisclosureGroup("运行记录") {
            Text(run.events.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled)
        }
    }

    @ViewBuilder private func controls(_ run: ResearchRun) -> some View {
        if run.phase == .done {
            HStack {
                Button("导出 Markdown") { launch { try await export(run) } }
                Button("保存为普通笔记") {
                    launch {
                        let db = try await checkedStore()
                        let run = try await db.current(run)
                        try await validate(run)
                        guard let scope else { throw ReaderFailure.cloudAccountChanged }
                        let data = Data(run.markdown.utf8)
                        guard data.count <= ReaderNoteRevision.maximumBodyBytes else {
                            throw ResearchFailure("正文超过 128 KiB。请导出完整 Markdown 后精简，原简报已保留。")
                        }
                        try await ReaderLibrary.shared.saveResearchNote(scope: scope, note: run.noteID,
                            revision: run.revisionID, title: run.goal, body: data)
                        feedback = "简报已保存。重复保存不会创建副本。"
                    }
                }
            }.disabled(work != nil)
        } else if !run.terminal {
            HStack {
                if work != nil && run.attempt != nil {
                    Button("暂停") { work?.cancel() }
                    Button("取消任务", role: .destructive) { cancelRequested = true; work?.cancel() }
                } else if work == nil {
                    if run.phase == .paused {
                        if run.review != nil {
                            Button("将不符项降为待核实并重验") { change(run, .downgrade) }
                        }
                        Button("继续") { change(run, .resume) }.disabled(run.rounds >= run.budget)
                        Button("增加 5 轮") { change(run, .extend) }.disabled(run.budget >= 100)
                    } else if run.runnable {
                        Button("开始") { launch { try await drive(run) } }
                    } else if run.phase == .deliver {
                        Button("确认交付") { change(run, .deliver) }.buttonStyle(.borderedProminent)
                    }
                    Button("取消任务", role: .destructive) { change(run, .cancel) }
                }
            }
        }
    }

    private func launch(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        cancelRequested = false
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { feedback = error.localizedDescription }
        }
    }

    private func reload() async throws {
        let location = try await ReaderLibrary.shared.researchLocation()
        if scope != location.scope {
            runs = []
            selected = nil
            goal = ""
            acceptance = ""
            sources = [.init()]
        }
        let db = try ResearchStore(url: location.url)
        scope = location.scope
        store = db
        let history = try await db.history()
        var latest = history.runs
        if history.damaged > 0 { feedback = "有 \(history.damaged) 条研究记录未通过完整性检查，已保留原记录。" }
        for i in latest.indices {
            if let attempt = latest[i].attempt, attempt.process != ResearchRun.process {
                latest[i] = try await db.update(latest[i], .recover)
            }
        }
        _ = try await checkedStore()
        runs = latest
        models = try await LocalChatService.shared.models(cache: SpeechCacheAccess.configuration()).map(\.id)
        if !models.contains(model) { model = models.first ?? "" }
    }

    private func checkedStore() async throws -> ResearchStore {
        guard let store, try await ReaderLibrary.shared.researchLocation().scope == scope else {
            runs = []
            selected = nil
            throw ReaderFailure.cloudAccountChanged
        }
        return store
    }

    private func validate(_ run: ResearchRun) async throws {
        guard let scope else { throw ReaderFailure.cloudAccountChanged }
        let selections = run.sources.compactMap { source in source.reference.map { ($0, source.text) } }
        guard !selections.isEmpty else { return }
        try await ReaderLibrary.shared.validateKnowledge(scope: scope, selections: selections)
        try Task.checkCancellation()
    }

    private func update(_ run: ResearchRun, _ action: ResearchRun.Action) async throws -> ResearchRun {
        let db = try await checkedStore()
        switch action {
        case .start, .finish, .deliver: try await validate(run)
        default: break
        }
        let next = try await db.update(run, action)
        if let index = runs.firstIndex(where: { $0.id == next.id }) { runs[index] = next }
        return next
    }

    private func change(_ run: ResearchRun, _ action: ResearchRun.Action) {
        launch {
            let next = try await update(run, action)
            answer = ""
            if next.runnable { try await drive(next) }
        }
    }

    private func drive(_ initial: ResearchRun) async throws {
        var run = initial
        let cache = SpeechCacheAccess.configuration()
        while run.runnable {
            try Task.checkCancellation()
            let db = try await checkedStore()
            run = try await update(run, .start)
            guard let attempt = run.attempt else { return }
            do {
                try Task.checkCancellation()
                let action = try await ResearchModel.step(run, cache: cache)
                try Task.checkCancellation()
                run = try await update(run, action)
            } catch {
                let action: ResearchRun.Action = Task.isCancelled
                    ? (cancelRequested ? .cancel : .pause) : .failed(attempt.id, error.localizedDescription)
                let stopped = try await db.update(run, action)
                if let i = runs.firstIndex(where: { $0.id == run.id }) { runs[i] = stopped }
                return
            }
        }
    }

    private func export(_ run: ResearchRun) async throws {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Research-\(run.id.uuidString).md"
        guard await panel.begin() == .OK, let url = panel.url else { return }
        let db = try await checkedStore()
        let current = try await db.current(run)
        try await validate(current)
        try Data(current.markdown.utf8).write(to: url, options: .atomic)
    }
}
#endif
