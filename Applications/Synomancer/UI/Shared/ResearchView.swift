import SwiftUI
import UniformTypeIdentifiers

struct ResearchView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store: ResearchStore?
    @State private var scope: UUID?
    @State private var runs: [ResearchRun] = []
    @State private var selected: UUID?
    @State private var editing: ResearchRun?
    @State private var rewriting: ResearchRun?
    @State private var claimIndex = 0
    @State private var revisionText = ""
    @State private var newerNotes = Set<UUID>()
    @State private var webApproval: ResearchRun?
    @State private var webQuery = ""
    @State private var editError: String?
    @State private var draft: [ResearchRun.Source] = []
    @State private var remoteOptions: [ResearchRemote.Option] = []
    @State private var remoteID = ""
    @State private var tokenBudget = 50000
    @State private var intake: ResearchRun?
    @State private var coding: ResearchRun?
    @State private var savingReport: ResearchRun?
    @State private var approval: ResearchRun?
    @State private var approvalAction: UUID?
    @State private var storeResponses = false
    @State private var nativeAction = false
    @State private var lookups: [ResearchStore.Lookup] = []
    private var option: ResearchRemote.Option? { remoteOptions.first { $0.id == remoteID } }
    @State private var goal = ""
    @State private var acceptance = ""
    @State private var sources = [ResearchRun.Source()]
    @State private var models: [String] = []
    @State private var model = ""
    @State private var budget = 12
    @State private var contextLimit = 32768
    @State private var minutes = 30
    @State private var autoSearch = false
    @State private var toolBudget = 24
    @State private var answer = ""
    @State private var work: Task<Void, Never>?
    @State private var cancelRequested = false
    @State private var gateMessage = ""
    #if os(macOS)
    @State private var translations = false
    #else
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var archiveToExport: ResearchArchive?
    @State private var choosingArchiveFolder = false
    @State private var exportFile: ResearchExportFile?
    @State private var exportingFile = false
    #endif
    @State private var archive: ResearchArchive?
    @State private var citedPage: ReaderWebSnapshot?
    @State private var evidencePage: ReaderWebSnapshot?
    @State private var evidenceBases = [ReaderKnowledgeBase]()
    @State private var deleting: ResearchRun?
    @State private var usage: ResearchStore.Usage?
    @State private var cleaning = false
    @State private var feedback: String?

    var body: some View {
        editorSheets
        .interactiveDismissDisabled(work != nil)
        .onChange(of: selected) { answer = "" }
        .onAppear { launch { try await reload() } }
        .onDisappear { work?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            work?.cancel()
            citedPage = nil
            evidencePage = nil
            evidenceBases = []
            runs = []
            lookups = []
            editing = nil
            archive = nil
            approval = nil
            intake = nil
            draft = []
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
        .alert("研究任务", isPresented: Binding(get: { feedback != nil }, set: { if !$0 { feedback = nil } })) {
            Button("好") { feedback = nil }
        } message: { Text(feedback ?? "") }
    }

    private var researchContent: some View {
        VStack(spacing: 0) {
            researchToolbar
            Divider()
            researchWorkspace
        }
        #if os(macOS)
        .frame(minWidth: 800, idealWidth: 900, minHeight: 560, idealHeight: 660)
        #endif
    }

    private var managementSheets: some View {
        researchContent
        .confirmationDialog("清理已结束的研究任务？", isPresented: $cleaning, presenting: usage) { _ in
            Button("删除列表中已完成和已取消的任务", role: .destructive) {
                let snapshots = runs.filter(\.terminal)
                launch {
                    let db = try await checkedStore()
                    try await db.clean(snapshots)
                    selected = nil
                    try await reload()
                }
            }
        } message: { usage in
            Text("检查点 \(usage.bytes) 字节，运行目录 \(usage.workspaceBytes) 字节，已结束 \(usage.terminal) 项。历史删除任务待核对 \(usage.pending) 个词元。已保存笔记、导出文件和未结算记录保留。")
        }
        #if os(macOS)
        .sheet(isPresented: $translations) { BookTranslationView(initial: nil) }
        #else
        .fileImporter(isPresented: $choosingArchiveFolder, allowedContentTypes: [.folder]) { result in
            guard let snapshot = archiveToExport else { return }
            archiveToExport = nil
            launch {
                let folder = try result.get()
                let accessing = folder.startAccessingSecurityScopedResource()
                defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
                try await exportArchive(snapshot, to: folder)
            }
        }
        .fileExporter(isPresented: $exportingFile, document: exportFile,
                      contentTypes: [exportFile?.type ?? .data], defaultFilename: exportFile?.name) { result in
            exportFile = nil
            if case .failure(let error) = result { feedback = error.localizedDescription }
        } onCancellation: {
            exportFile = nil
        }
        #endif
        .confirmationDialog("保存网页片段到知识库", isPresented: Binding(get: { evidencePage != nil },
            set: { if !$0 { evidencePage = nil } }), titleVisibility: .visible, presenting: evidencePage) { page in
            ForEach(evidenceBases) { base in
                Button(base.name) {
                    launch {
                        guard let scope else { throw ReaderFailure.cloudAccountChanged }
                        let updated = try await ReaderLibrary.shared.saveWebEvidence(scope: scope, base: base, page: page)
                        feedback = updated == base ? "已包含此网页片段。" : "已保存至「\(base.name)」。"
                    }
                }
            }
        } message: { page in
            Text(verbatim: page.url.absoluteString + " · 只保存此片段，不重新联网。")
        }
        .sheet(item: $citedPage) { ReaderSnapshotView(page: $0, scope: scope) }
        .sheet(item: $archive, onDismiss: {
            #if os(iOS)
            if archiveToExport != nil { choosingArchiveFolder = true }
            #endif
        }) { snapshot in
            VStack {
                ResearchArchiveDetail(archive: snapshot, scope: scope)
                HStack {
                    Button("取消") { archive = nil }
                    Spacer()
                    Button("选择保存目录") {
                        archive = nil
                        #if os(macOS)
                        launch { try await exportArchive(snapshot) }
                        #else
                        archiveToExport = snapshot
                        #endif
                    }.buttonStyle(.borderedProminent)
                }.padding()
            }.researchPanelSize(width: 650, height: 560)
        }
    }

    private var editorSheets: some View {
        managementSheets
        .sheet(item: $rewriting) { run in
            VStack(alignment: .leading) {
                Text("改写论断 \(claimIndex + 1)").font(.headline)
                Text("保留原分类与引用。确认后撤回旧核验，并重新核验全部论断。")
                TextEditor(text: $revisionText).frame(height: 120)
                HStack {
                    Button("取消") { rewriting = nil }
                    Spacer()
                    Button("确认改写并重验") {
                        rewriting = nil
                        change(run, .rewrite(claimIndex, revisionText))
                    }.disabled(!ResearchRun.valid(revisionText, 2048) || revisionText == run.claims[claimIndex].text)
                }
            }.padding().researchPanelSize(width: 540)
        }
        .confirmationDialog("允许本次公开检索？", isPresented: Binding(get: { webApproval != nil },
            set: { if !$0 { webApproval = nil } }), titleVisibility: .visible, presenting: webApproval) { run in
            Button("发送检索词并读取最多两篇文章") {
                let query = webQuery
                launch { try await collectWeb(run, query: query) }
            }
        } message: { _ in
            Text(verbatim: "将向 zh.wikipedia.org 发送以下检索词，并读取同站文章。请先检查是否包含私人资料。\n" + webQuery)
        }
        .sheet(item: $editing) { run in
            VStack(alignment: .leading, spacing: 12) {
                Text("调整来源").font(.headline)
                if let query = run.searchQuery { Text(verbatim: "建议检索词：" + query) }
                Text("将保留已有用量和未变的前缀引文，重新组稿和核验。保存后手动开始。")
                ScrollView {
                    ResearchSources(scope: scope, sources: $draft, suggestion: run.searchQuery ?? "",
                                    hideLinked: run.needsValidation == true)
                }
                if let editError { Text(editError).foregroundStyle(.orange) }
                HStack {
                    Button("取消") { editing = nil }
                    Spacer()
                    Button("验证并保存") {
                        let updated = draft
                        launch {
                            do {
                                _ = try await update(run, .revise(updated))
                                editing = nil
                            } catch { editError = error.localizedDescription }
                        }
                    }.disabled(run.needsValidation != true && draft == run.sources)
                }
            }.padding().researchPanelSize(width: 620, height: 540).disabled(work != nil).interactiveDismissDisabled(work != nil)
        }
        .sheet(item: $intake) { intakeSheet($0) }
        .sheet(item: $savingReport) { report in
            if let scope, let store {
                ResearchNotePreview(run: report, scope: scope, store: store) {
                    feedback = "已保存笔记。"
                }
            }
        }
        .sheet(item: $approval) { run in approvalView(run) }
    }

    private func intakeSheet(_ run: ResearchRun) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("确认研究任务").font(.title2.bold())
            Text(verbatim: run.goal).bold()
            Text(verbatim: "验收条件 · " + run.acceptance)
            Text(verbatim: run.model + " · " + (run.remote?.endpoint.absoluteString ?? "本机 KernStride"))
            Text("最多 \(run.budget) 轮 · \(run.limits?.seconds ?? 0) 秒 · 上下文 \(run.limits?.context ?? 0) 词元")
            if let remote = run.remote {
                Text("总预算 \(remote.limit) 词元，每轮发送前单独批准。")
                if remote.storeResponses == true { Text("已选择由 OpenAI 存储请求与响应以便手动补查。").foregroundStyle(.orange) }
            }
            Text("仅可自动检索已授权的 \(Set(run.limits?.searchBases ?? []).count) 个知识库。网页取材另行确认。")
            ScrollView {
                ForEach(run.sources) { source in
                    let title = source.title + " · " + String(source.version.prefix(12))
                    DisclosureGroup(title) {
                        Text(verbatim: source.text).textSelection(.enabled)
                    }
                }
            }
            HStack {
                Button("返回修改") { intake = nil }
                Spacer()
                Button(run.remote == nil ? "确认并在本机开始" : "确认并预览首轮") {
                    intake = nil
                    launch { try await start(run) }
                }.disabled(work != nil).buttonStyle(.borderedProminent)
            }
        }.padding().researchPanelSize(width: 600, height: 520)
    }

    private var researchToolbar: some View {
        HStack {
            #if os(macOS)
            Label("研究与译书", systemImage: "doc.text.magnifyingglass").font(.headline)
            Spacer()
            Button("译书任务", systemImage: "character.book.closed") { translations = true }.disabled(work != nil)
            #else
            Text("研究").font(.headline)
            Spacer()
            #endif
            if !lookups.isEmpty { lookupMenu }
            Button("存储与清理") {
                launch {
                    let db = try await checkedStore()
                    usage = try await db.usage()
                    cleaning = true
                }
            }.disabled(work != nil)
            Button("刷新", systemImage: "arrow.clockwise") { launch { try await reload() } }.disabled(work != nil)
            Button("关闭") { dismiss() }.disabled(work != nil)
        }.padding()
    }

    private var lookupMenu: some View {
        Menu("补查已存储回执（\(lookups.count)）") {
            ForEach(lookups) { item in
                let label = runs.first { $0.id == item.run }?.goal ?? "已删除 · 仅对账"
                let title = String(label.prefix(20)) + " · " + String(item.id.uuidString.prefix(8))
                Button(title) { lookup(item) }
            }
        }.disabled(work != nil).help("只查询已有 OpenAI 响应，不会重新发送原文。")
    }

    private func lookup(_ item: ResearchStore.Lookup) {
        launch {
            let db = try await checkedStore()
            try await ResearchRemote.lookup(item, store: db)
            try await reload()
            feedback = "已核对用量。仅有效且获准的暂停步骤可采纳原结果。"
        }
    }

    @ViewBuilder private var researchWorkspace: some View {
        #if os(iOS)
        if horizontalSizeClass == .compact {
            VStack(spacing: 0) {
                Picker("研究任务", selection: $selected) {
                    Text("新建研究").tag(nil as UUID?)
                    ForEach(runs) { run in
                        Text(run.goal).tag(Optional(run.id))
                    }
                }.disabled(work != nil)
                researchDetail
            }
        } else {
            researchColumns
        }
        #else
        researchColumns
        #endif
    }

    private var researchColumns: some View {
        HStack(spacing: 0) {
            VStack {
                Button("新建研究", systemImage: "plus") { selected = nil }.padding(.top)
                List(runs, selection: $selected) { run in
                    VStack(alignment: .leading) {
                        Text(run.goal).lineLimit(2)
                        Text(run.waitingApproval ? "等待审批" : run.phase.rawValue)
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).tag(run.id)
                }
            }.frame(width: 205).disabled(work != nil)
            Divider()
            researchDetail
        }
    }

    private var researchDetail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let run = runs.first(where: { $0.id == selected }) { detail(run) }
                else { creation }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(22)
        }
    }

    private var chosenRemote: ResearchRun.Remote? {
        option.map { item in
            ResearchRun.Remote(service: item.service.id, endpoint: item.endpoint, limit: tokenBudget,
                storeResponses: storeResponses && item.endpoint.absoluteString == "https://api.openai.com/v1/responses",
                nativeAction: nativeAction && item.service.useResponses, temperatureEnabled: item.service.sendTemperature)
        }
    }

    private var creation: some View {
        Group {
            Text("新建研究").font(.title2.bold())
            #if os(macOS)
            Text("默认使用本机 KernStride。网页访问和远程模型分别授权。任务和资料快照保存在本机当前账户。请仅粘贴获准留存的普通文本，不要包含私密笔记或受限文档。")
                .foregroundStyle(.secondary)
            #else
            Text("使用在设置中配置的 OpenAI 服务。每轮远程推理和网页访问分别确认。")
                .foregroundStyle(.secondary)
            #endif
            TextField("研究目标", text: $goal, axis: .vertical)
            TextField("验收条件，例如比较结论并列出证据缺口", text: $acceptance, axis: .vertical)
            Picker("推理服务", selection: $remoteID) {
                #if os(macOS)
                Text("本机 KernStride").tag("")
                #else
                if remoteOptions.isEmpty { Text("请先在设置中配置 OpenAI").tag("") }
                #endif
                ForEach(remoteOptions) { item in
                    Text("OpenAI · " + item.service.name + " · " + item.model).tag(item.id)
                }
            }
            if let option {
                Text(verbatim: option.endpoint.absoluteString).foregroundStyle(.secondary)
                if option.service.useResponses {
                    Toggle("使用 Responses 单动作函数调用", isOn: $nativeAction)
                }
                if chosenRemote?.canLookup == true {
                    Toggle("允许 OpenAI 存储本任务每轮请求和响应以供中断后补查", isOn: $storeResponses)
                }
                Stepper("远程预算 \(tokenBudget) 个词元 · 每轮单独审批", value: $tokenBudget, in: 5000...1000000, step: 5000)
            } else {
                Picker("本地模型", selection: $model) {
                    if models.isEmpty { Text("未发现模型").tag("") }
                    ForEach(models, id: \.self) { Text($0).tag($0) }
                }
            }
            Stepper("最多 \(budget) 轮 · 每份资料取证一轮，组稿和核验各一轮", value: $budget, in: 3...100)
            DisclosureGroup("执行限制与授权") {
                Stepper("最长执行 \(minutes) 分钟", value: $minutes, in: 5...1440, step: 5)
                Stepper("声明上下文 \(contextLimit) 词元", value: $contextLimit, in: 4096...1048576, step: 4096)
                Text("模型须支持按指令返回单个 JSON 对象。按输入字节和输出上限估算，实际容量由模型决定。").font(.caption)
                Stepper("共享检索预算 \(toolBudget) 次 · 每库每词或每次网页取材计一次", value: $toolBudget, in: 1...96)
                Toggle("允许补证时自动检索本次已选片段所属的知识库", isOn: $autoSearch)
                Text("仅取不同来源的正文，每次最多追加两段。网页和远程发送仍单独批准。").font(.caption)
            }
            ResearchSources(scope: scope, sources: $sources)
            HStack {
                Spacer()
                Button("检查任务与授权…") {
                    launch {
                        _ = try await checkedStore()
                        let target = chosenRemote
                        let run = try ResearchRun(goal: goal, acceptance: acceptance, sources: sources,
                                                  model: option?.model ?? model, budget: budget, remote: target,
                                                  limits: .init(context: contextLimit, seconds: minutes * 60,
                                                      searchBases: autoSearch ? sources.compactMap { $0.reference?.base } : [], toolLimit: toolBudget))
                        try await validate(run)
                        if let remote = run.remote {
                            try ResearchRemote.check(run)
                            guard try run.estimate() <= remote.limit else { throw ResearchFailure("首轮预留超过总预算，请缩短资料或增加额度。") }
                        }
                        intake = run
                    }
                }.buttonStyle(.borderedProminent).disabled((option == nil && model.isEmpty) || store == nil)
            }
        }.disabled(work != nil)
        .onChange(of: remoteID) { storeResponses = false }
        .task(id: remoteID + "|" + model) {
            let profile = try? await store?.profile(model: option?.model ?? model, remote: chosenRemote)
            guard !Task.isCancelled else { return }
            contextLimit = profile?.0 ?? 32768
            nativeAction = profile?.1 ?? false
        }
    }

    private func start(_ run: ResearchRun) async throws {
        let db = try await checkedStore()
        try await validate(run)
        try Task.checkCancellation()
        try await db.create(run)
        runs.insert(run, at: 0)
        selected = run.id
        goal = ""
        acceptance = ""
        sources = [.init()]
        remoteID = ""
        storeResponses = false
        autoSearch = false
        try await drive(run)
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
        if let remote = run.remote {
            Text(verbatim: remote.endpoint.absoluteString)
            if run.reserved > 0 && run.attempt == nil {
                Text("仍有待核对的旧请求。继续会发起新尝试，可能重复计费。可优先从顶部补查已存储回执。").foregroundStyle(.orange)
            }
            Text("总预算 \(remote.limit) · 预留及待确认 \(run.reserved) 个词元").foregroundStyle(.secondary)
        }
        if !gateMessage.isEmpty { Text(verbatim: gateMessage) }
        if run.interruptedUsage != nil { Text("已对账，等待原结果。继续新一轮将放弃旧结果。").foregroundStyle(.orange) }
        if run.waitingForBudget == true { Text("等待对账释放额度").foregroundStyle(.orange) }
        else if run.blocked == true { Text("已阻塞 · 恢复前将重新检查环境").foregroundStyle(.orange) }
        else if run.waitingApproval { Text("等待本轮授权 · 未发送") }
        if run.limits != nil {
            Text("剩余 \(Int(run.remainingTime)) 秒 · 补证 \(run.searchCount ?? 0)/3").font(.caption)
        }
        Text("共享检索额度 \(run.toolCount ?? 0)/\(run.toolLimit) · 并发检索共用执行时间").font(.caption)
        if let tools = run.tools { ProgressView("正在取材 · \(tools.queries.count) 个子任务") }
        if let reason = run.reason { Text(reason).foregroundStyle(.orange) }
        if let question = run.question {
            Text(question.text).bold()
            TextField("补充信息", text: $answer, axis: .vertical)
            Button("回答并继续") { change(run, .answer(question.id, answer)) }
                .disabled(work != nil || answer.isEmpty)
        }
        Text("已取证 \(run.covered)/\(run.sources.count) 份 · \(run.evidence.count) 条引文 · 核验回跳 \(run.hops ?? 0)/2").font(.caption)
        if newerNotes.contains(run.id) {
            Text("笔记已有新版本，本次仍引用获准的原修订。").foregroundStyle(.orange)
        }
        if run.needsValidation != true {
            ForEach(run.pendingQueries, id: \.self) { query in
                if let inquiry = run.inquiries?.first(where: { $0.query == query }) {
                    Text(verbatim: "待查事实：" + inquiry.question)
                }
                Text(verbatim: "建议检索词：" + query).textSelection(.enabled)
                #if os(macOS)
                Button("预览中文维基百科取材…") { webQuery = query; webApproval = run }.disabled(work != nil)
                #endif
            }
        }
        if !run.terminal && work == nil && run.attempt == nil {
            Button("补证或调整来源", systemImage: "doc.badge.plus") { editError = nil; draft = run.sources; editing = run }
        }
        controls(run)
        Menu("导出运行归档") {
            Button("预览允许导出的产物") { previewArchive(run, stateOnly: false) }
            if run.sources.contains(where: { $0.reference != nil }) && run.needsValidation != true {
                Button("预览并附带受限来源定位信息（不含正文）…") {
                    previewArchive(run, stateOnly: false, shareLocators: true)
                }
            }
            Button("另存脱敏运行日志…") {
                launch {
                    #if os(macOS)
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "events.jsonl"
                    guard await panel.begin() == .OK, let url = panel.url else { return }
                    #endif
                    let current = try await checkedStore().current(run)
                    let journal = try ResearchArchive.trace(current)
                    #if os(macOS)
                    try journal.write(to: url, options: .atomic)
                    #else
                    showExport(journal, name: "events.jsonl")
                    #endif
                }
            }
            Button("仅导出状态和轨迹") { previewArchive(run, stateOnly: true) }
        }.fixedSize().disabled(work != nil)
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
                if run.needsValidation == true && source.reference != nil { Text("待验证的知识库来源") }
                else {
                    DisclosureGroup(source.title) {
                        Text(verbatim: source.text).textSelection(.enabled)
                        if let origin = source.web {
                            Button("保存此网页片段到知识库…") {
                                launch {
                                    guard let scope else { throw ReaderFailure.cloudAccountChanged }
                                    let bases = try await ReaderLibrary.shared.knowledgeCatalog(scope: scope).0
                                    try Task.checkCancellation()
                                    guard !bases.isEmpty else { throw ResearchFailure("请先创建知识库。") }
                                    evidenceBases = bases
                                    evidencePage = try ReaderWebSnapshot(address: origin.url.absoluteString,
                                        title: source.title, text: source.text, captured: origin.fetched, fetched: true)
                                }
                            }.disabled(work != nil)
                        }
                        if let ref = source.reference, case .web = ref.entry.member {
                            Button("打开引用时的网页快照") {
                                launch {
                                    guard let scope else { throw ReaderFailure.cloudAccountChanged }
                                    let page = try await ReaderLibrary.shared.citedWebSnapshot(
                                        scope: scope, reference: ref, text: source.text)
                                    try Task.checkCancellation()
                                    guard self.scope == scope else { throw ReaderFailure.cloudAccountChanged }
                                    citedPage = page
                                }
                            }.disabled(work != nil)
                        }
                    }
                }
            }
        }
        if !run.claims.isEmpty && !run.tripped && !run.awaitingConfirmation && [.deliver, .paused].contains(run.phase) && work == nil {
            Menu("修订简报并重新核验") {
                Button("保留证据，重新组稿") { change(run, .replan) }
                ForEach(run.claims.indices, id: \.self) { index in
                    Button("改写 · " + String(run.claims[index].text.prefix(40))) {
                        revisionText = run.claims[index].text
                        claimIndex = index
                        rewriting = run
                    }
                }
                if run.claims.count > 1 {
                    ForEach(run.claims.indices, id: \.self) { index in
                        Button("删除并重验 · " + String(run.claims[index].text.prefix(40))) { change(run, .removeClaim(index)) }
                    }
                }
            }
        }
        if let history = run.searches, run.needsValidation != true {
            DisclosureGroup("补证与筛选记录") {
                ForEach(history, id: \.round) { record in
                    Text("第 \(record.round) 轮").bold()
                    ForEach(record.inquiries, id: \.query) { inquiry in
                        Text(verbatim: inquiry.question + " → " + inquiry.query)
                    }
                    Text(verbatim: record.decisions.joined(separator: "\n")).font(.caption.monospaced())
                }
            }
        }
        DisclosureGroup("运行记录") {
            Text(run.events.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled)
        }
    }

    @ViewBuilder private func controls(_ run: ResearchRun) -> some View {
        if run.phase == .done {
            HStack {
                #if os(macOS)
                Button("转为代码任务…") {
                    launch {
                        let current = try await checkedStore().current(run)
                        try await validate(current)
                        coding = current
                    }
                }
                .sheet(item: $coding) { frozen in
                    CodeReviewView(initialGoal: frozen.goal,
                        research: "研究 \(frozen.revisionID) · \(CodeReview.digest(Data(frozen.markdown.utf8)))\n\(frozen.acceptance)\n") {
                        let current = try await checkedStore().current(frozen)
                        guard current.revisionID == frozen.revisionID, current.phase == .done,
                              current.markdown.utf8.elementsEqual(frozen.markdown.utf8) else {
                            throw CodeReview.Failure("研究记录已变化，请重新交接。")
                        }
                        try await validate(current)
                    }
                }
                #endif
                Button("导出 Markdown") { launch { try await export(run) } }
                Button("预览追加或选存证据…") {
                    launch {
                        let current = try await checkedStore().current(run)
                        try await validate(current)
                        savingReport = current
                    }
                }
                Button(run.markdown.utf8.count > ReaderNoteRevision.maximumBodyBytes ? "保存节选笔记和 Markdown 全文附件" : "保存为普通笔记") {
                    launch {
                        let db = try await checkedStore()
                        let run = try await db.current(run)
                        try await validate(run)
                        guard let scope else { throw ReaderFailure.cloudAccountChanged }
                        let data = Data(run.markdown.utf8)
                        try await ReaderLibrary.shared.saveResearchNote(scope: scope, note: run.noteID,
                            revision: run.revisionID, title: run.goal, body: data)
                        feedback = "简报已保存。重复保存不会创建副本。"
                    }
                }
            }.disabled(work != nil)
        } else if !run.terminal {
            HStack {
                if work != nil && (run.tools != nil || !gateMessage.isEmpty) {
                    Button("停止等待或取材") { work?.cancel() }
                } else if work != nil && run.attempt != nil {
                    Button("暂停") { work?.cancel() }
                    Button("取消任务", role: .destructive) { cancelRequested = true; work?.cancel() }
                } else if work == nil {
                    if run.phase == .paused {
                        if run.tripped {
                            Button("确认检查并解除暂停") { change(run, .resetFailures) }
                        }
                        if run.searchQuery != nil && !run.tripped {
                            Button("重试授权库检索") {
                                launch {
                                    let next = try await supplement(run)
                                    if next.runnable { try await drive(next) }
                                }
                            }.disabled(run.limits?.searchBases.isEmpty != false)
                        }
                        if run.toolLimit <= 176 {
                            Button("增加 24 次检索") { change(run, .extendTools) }
                        }
                        if run.review != nil && !run.tripped {
                            Button("将不符项降为待核实并重验") { change(run, .downgrade) }
                        }
                        if run.awaitingConfirmation {
                            Button("确认修订简报并重新核验") { change(run, .confirm) }
                        } else {
                            Button("继续") { change(run, .resume) }.disabled(run.tripped || run.rounds >= run.budget || run.needsValidation == true)
                        }
                        if run.limits != nil {
                            Button("增加 5 分钟") { change(run, .extendTime) }
                        }
                        Button("增加 5 轮") { change(run, .extend) }.disabled(run.budget >= 100)
                    } else if run.runnable {
                        Button(run.remote == nil ? "开始" : "预览本轮发送") { launch { try await drive(run) } }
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
        if let warning = try await db.rebuildWorkspace() { feedback = warning }
        try await db.restoreReceipts()
        let history = try await db.history()
        var latest = history.runs
        if history.damaged > 0 { feedback = "有 \(history.damaged) 条研究记录未通过完整性检查，已保留原记录。" }
        for i in latest.indices {
            if let tools = latest[i].tools, tools.process != ResearchRun.process {
                latest[i] = try await db.update(latest[i], .recoverTools)
            }
            if let attempt = latest[i].attempt, attempt.process != ResearchRun.process {
                latest[i] = try await db.recoverInterrupted(latest[i])
            }
            let run = latest[i]
            if !run.terminal && run.needsValidation != true && run.attempt == nil {
                do { try await validate(run) }
                catch is ReaderKnowledgeError { latest[i] = try await db.update(run, .invalidate) }
            }
            let candidate = latest[i]
            if candidate.reserved > 0 || candidate.interruptedUsage != nil, candidate.attempt == nil {
                let allowed = candidate.interrupted != nil && candidate.needsValidation != true &&
                    (try? ResearchRemote.checkConfiguration(candidate)) != nil
                if let projected = try await db.project(candidate, permitContent: allowed) { latest[i] = projected }
            }
        }
        _ = try await db.project(nil, permitContent: false)
        let pending = try await db.lookups()
        _ = try await checkedStore()
        lookups = pending
        runs = latest
        remoteOptions = (try? ResearchRemote.choices()) ?? []
        #if os(macOS)
        if option == nil { remoteID = "" }
        models = (try? await LocalChatService.shared.models(cache: SpeechCacheAccess.configuration()).map(\.id)) ?? []
        if !models.contains(model) { model = models.first ?? "" }
        #else
        if option == nil { remoteID = remoteOptions.first?.id ?? "" }
        #endif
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
        let newer = try await ReaderLibrary.shared.validateResearchSources(scope: scope, selections: selections)
        if newer { newerNotes.insert(run.id) } else { newerNotes.remove(run.id) }
        try Task.checkCancellation()
    }

    private func update(_ run: ResearchRun, _ action: ResearchRun.Action) async throws -> ResearchRun {
        let db = try await checkedStore()
        var accepted = action
        switch action {
        case .revise, .collect:
            var candidate = run
            try candidate.apply(action)
            try await validate(candidate)
        case .reserveTools, .start, .approve, .finish, .deliver, .resume, .answer, .downgrade, .replan, .removeClaim, .rewrite, .confirm:
            do { try await validate(run) }
            catch is ReaderKnowledgeError {
                accepted = .invalidate
            }
        default: break
        }
        try Task.checkCancellation()
        let binding: UUID?
        if case .approve = accepted {
            guard let approvalAction else { throw ResearchFailure("缺少审批动作，请重新预览。") }
            binding = approvalAction
        } else { binding = nil }
        let next = try await db.update(run, accepted, receipt: action, approvalAction: binding)
        if let warning = await db.workspaceError { feedback = warning }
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

    @ViewBuilder private func approvalView(_ run: ResearchRun) -> some View {
        if let remote = run.remote, let digest = try? run.approvalID(), let prompt = try? run.prompt(),
           let estimate = try? run.estimate() {
            VStack(alignment: .leading, spacing: 12) {
                Text("批准第 \(run.rounds + 1) 轮 · \(run.phase.rawValue)").font(.title2.bold())
                Text(verbatim: run.model + " · " + remote.endpoint.absoluteString).textSelection(.enabled)
                Text("本轮预留 \(estimate) 个词元，含最多 \(ResearchRun.outputLimit) 个输出词元。剩余额度 \(remote.limit - run.tokens - run.reserved)。")
                if let approvalAction {
                    Text("动作 \(approvalAction.uuidString) · \(remote.nativeAction == true ? "函数调用" : "受控 JSON")").font(.caption)
                }
                if remote.storeResponses == true {
                    Text("本轮请求和响应允许存储在 OpenAI，并关联随机尝试 ID 以便补查。").foregroundStyle(.orange)
                }
                if run.reserved > 0 { Text("继续可能重复计费，旧预留仍保留。").foregroundStyle(.orange) }
                Text("仅向上述服务发送下列系统指令和用户正文。请确认有权外发，服务可能收费。")
                ScrollView {
                    Text(verbatim: ResearchRun.instruction + "\n\n" + prompt)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                HStack {
                    Button("暂不发送") { approval = nil }
                    Spacer()
                    Button("仅批准本轮") {
                        approval = nil
                        launch { try await drive(run, approvalID: digest) }
                    }.buttonStyle(.borderedProminent).disabled(estimate > remote.limit - run.tokens - run.reserved)
                }
            }.padding().researchPanelSize(width: 650, height: 520)
        }
    }

    private func drive(_ initial: ResearchRun, approvalID: String? = nil) async throws {
        var run = initial
        let cache = SpeechCacheAccess.configuration()
        let initialGate = await LocalChatService.shared.researchGate
        defer { gateMessage = "" }
        while run.runnable {
            if run.remote == nil {
                if await LocalChatService.shared.researchGate.1 {
                    gateMessage = "排队中，等待前台任务释放本机模型 · 不计轮次和执行时间"
                }
                guard try await LocalChatService.shared.waitForResearchSlot(generation: initialGate.0) else {
                    _ = try await update(run, .block("图像任务已请求显存，研究在已提交步骤暂停。可在图像任务结束后继续。"))
                    return
                }
                gateMessage = ""
            }
            try Task.checkCancellation()
            let db = try await checkedStore()
            if run.remote != nil {
                do { try await validate(run) }
                catch is ReaderKnowledgeError { _ = try await update(run, .invalidate); return }
                do {
                    try ResearchRemote.check(run)
                    try run.preflight()
                    if let remote = run.remote, try run.estimate() > remote.limit - run.tokens - run.reserved {
                        _ = try await update(run, .blockBudget)
                        return
                    }
                }
                catch { _ = try await update(run, .block(error.localizedDescription)); return }
                guard let approvalID else {
                    approvalAction = try await db.pendingApproval(run)
                    approval = run
                    return
                }
                run = try await update(run, .approve(approvalID))
            } else {
                guard models.contains(run.model) else {
                    _ = try await update(run, .block("本机模型不可用，请恢复模型后刷新。"))
                    return
                }
                run = try await update(run, .start)
            }
            guard let attempt = run.attempt else { return }
            var receipt: ResearchRun.Action?
            do {
                try Task.checkCancellation()
                let action: ResearchRun.Action
                if run.remote != nil {
                    action = try await ResearchRemote.step(run, store: db, validate: {
                        _ = try await checkedStore()
                        try await validate(run)
                    })
                }
                else {
                    _ = try await db.claim(run)
                    action = try await ResearchModel.step(run, cache: cache)
                }
                receipt = action
                try Task.checkCancellation()
                run = try await update(run, action)
                receipt = nil
            } catch {
                let action: ResearchRun.Action = Task.isCancelled
                    ? (cancelRequested ? .cancel : .pause) : .failed(attempt.id, run.remote == nil ? error.localizedDescription : "远程调用未完成或来源已变化。未确认的预留仍计入预算。")
                let stopped = try await db.update(run, action, receipt: receipt)
                if run.remote != nil {
                    let pending = try await db.lookups()
                    _ = try await checkedStore()
                    lookups = pending
                }
                if let i = runs.firstIndex(where: { $0.id == run.id }) { runs[i] = stopped }
                return
            }
            if run.searchQuery != nil { run = try await supplement(run) }
            if run.remote != nil { return }
        }
    }

    private func supplement(_ run: ResearchRun) async throws -> ResearchRun {
        guard let scope, let limits = run.limits else { return run }
        let allowed = Set(limits.searchBases).intersection(run.sources.compactMap { $0.reference?.base })
        guard !allowed.isEmpty else { return run }
        let bases = try await ReaderLibrary.shared.knowledgeCatalog(scope: scope).0
        var queries = [String]()
        var jobs = [@Sendable () async throws -> [ResearchRun.Source]]()
        for query in run.pendingQueries {
            for base in bases where allowed.contains(base.id) {
                queries.append(query)
                jobs.append {
                    let result = try await ReaderLibrary.shared.searchKnowledge(scope: scope, base: base, query: query)
                    return result.hits.map { .init(title: $0.title, text: $0.text, reference: $0.reference) }
                }
            }
        }
        guard !queries.isEmpty else { return run }
        return try await collect(run, queries: queries, web: false, jobs: jobs)
    }

    private func collect(_ run: ResearchRun, queries: [String], web: Bool,
                         jobs: [@Sendable () async throws -> [ResearchRun.Source]]) async throws -> ResearchRun {
        let db = try await checkedStore()
        let active = try await update(run, .reserveTools(queries, web: web))
        guard let batch = active.tools else { return active }
        do {
            let hits = try await active.collectResults(jobs)
            return try await update(active, .collect(.init(active, hits: hits, approvedWeb: web)))
        } catch {
            let stopped = try await db.update(active, .stopTools(batch.id))
            if let index = runs.firstIndex(where: { $0.id == run.id }) { runs[index] = stopped }
            throw error
        }
    }

    private func collectWeb(_ run: ResearchRun, query: String) async throws {
        let next = try await collect(run, queries: [query], web: true, jobs: [{ try await ResearchWeb.supplement(query) }])
        if next.runnable { try await drive(next) }
    }

    private func previewArchive(_ run: ResearchRun, stateOnly: Bool, shareLocators: Bool = false) {
        launch {
            let current = try await checkedStore().current(run)
            if shareLocators { try await validate(current) }
            #if os(iOS)
            archiveToExport = nil
            #endif
            archive = try ResearchArchive.prepare(current, stateOnly: stateOnly, shareLocators: shareLocators, includeTrace: !stateOnly)
        }
    }

    #if os(macOS)
    private func exportArchive(_ snapshot: ResearchArchive) async throws {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        guard await panel.begin() == .OK, let folder = panel.url else { return }
        try await exportArchive(snapshot, to: folder)
    }
    #endif

    private func exportArchive(_ snapshot: ResearchArchive, to folder: URL) async throws {
        let db = try await checkedStore()
        guard let run = runs.first(where: { $0.id == snapshot.state.run_id }),
              run.revision == snapshot.state.checkpoint_seq else { throw ResearchFailure("检查点已变化，请重新预览。") }
        let current = try await db.current(run)
        if snapshot.state.locators != nil { try await validate(current) }
        try Task.checkCancellation()
        #if os(macOS)
        let url = try snapshot.exportWorkspace(to: folder)
        feedback = "已导出 .agent_workspace/" + url.lastPathComponent + "（访达按 ⇧⌘. 显示隐藏目录）"
        #else
        let url = try snapshot.export(to: folder)
        feedback = "已导出归档目录 " + url.lastPathComponent
        #endif
    }

    private func export(_ run: ResearchRun) async throws {
        let name = "Research-\(run.id.uuidString).md"
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        guard await panel.begin() == .OK, let url = panel.url else { return }
        #endif
        let db = try await checkedStore()
        let current = try await db.current(run)
        try await validate(current)
        let data = Data(current.markdown.utf8)
        #if os(macOS)
        try data.write(to: url, options: .atomic)
        #else
        showExport(data, name: name)
        #endif
    }

    #if os(iOS)
    private func showExport(_ data: Data, name: String) {
        exportFile = ResearchExportFile(data: data, name: name)
        exportingFile = true
    }
    #endif
}

private struct ResearchNotePreview: View {
    let run: ResearchRun
    let scope: UUID
    let store: ResearchStore
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var notes = [ReaderNoteRevision]()
    @State private var target: UUID?
    @State private var selected = Set<Int>()
    @State private var evidenceOnly = false
    @State private var operation = UUID()
    @State private var issue: String?
    @State private var busy = false

    private var base: ReaderNoteRevision? { notes.first { $0.id == target } }
    private var content: String {
        let prefix = base.map { $0.markdown + "\n\n" } ?? ""
        guard evidenceOnly else { return prefix + run.markdown }
        var text = prefix + "## 研究证据\n"
        for index in selected.sorted() where run.evidence.indices.contains(index) {
            let item = run.evidence[index]
            guard let title = run.source(for: item)?.title else { continue }
            let value = "[\(index + 1)] \(title)\n版本 \(item.version) · 偏移 \(item.offset)\(item.annotation)\n" + item.quote
            text += "\n" + value.components(separatedBy: .newlines).map { "    " + $0 }.joined(separator: "\n") + "\n"
        }
        return text
    }
    var body: some View {
        VStack(alignment: .leading) {
            Picker("保存位置", selection: $target) {
                Text("新建笔记").tag(UUID?.none)
                ForEach(notes) { Text(verbatim: $0.title).tag(Optional($0.id)) }
            }
            Toggle("仅保存所选证据", isOn: $evidenceOnly)
            if evidenceOnly {
                ForEach(run.evidence.indices, id: \.self) { index in
                    let item = run.evidence[index]
                    let title = run.source(for: item)?.title ?? "来源不可用"
                    Toggle("[\(index + 1)] \(title) · \(item.quote.prefix(42))", isOn: Binding(get: { selected.contains(index) }, set: { value in
                        if value { selected.insert(index) } else { selected.remove(index) }
                    }))
                }
            }
            ScrollView {
                Text(verbatim: content).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if content.utf8.count > ReaderNoteRevision.maximumBodyBytes {
                Text("超出笔记长度限制。可减少证据，或在简报页保存节选笔记和全文附件。").foregroundStyle(.orange)
            }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("保存预览内容") { save() }
                    .disabled((evidenceOnly && selected.isEmpty) || content.utf8.count > ReaderNoteRevision.maximumBodyBytes)
            }
        }.padding().researchPanelSize(width: 600, height: 550).disabled(busy)
        .interactiveDismissDisabled(busy)
        .task {
            do { notes = try await ReaderLibrary.shared.answerTargets(scope: scope) }
            catch { issue = error.localizedDescription }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in dismiss() }
    }

    private func save() {
        let destination = base
        let data = Data(content.utf8)
        busy = true
        Task {
            defer { busy = false }
            do {
                let current = try await store.current(run)
                let selections = current.sources.compactMap { source in source.reference.map { ($0, source.text) } }
                if !selections.isEmpty { _ = try await ReaderLibrary.shared.validateResearchSources(scope: scope, selections: selections) }
                let full = destination == nil && !evidenceOnly
                try await ReaderLibrary.shared.saveResearchNote(scope: scope, note: destination?.noteID ?? (full ? run.noteID : operation),
                    revision: full ? run.revisionID : operation, title: destination?.title ?? run.goal, body: data, target: destination)
                saved()
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct ResearchSources: View {
    let scope: UUID?
    @Binding var sources: [ResearchRun.Source]
    var suggestion = ""
    var hideLinked = false
    @State private var browsing = false
    @State private var web = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button("从知识库检索书籍和笔记", systemImage: "books.vertical") { browsing = true }
                .disabled(scope == nil)
            Button("从公开网页取材", systemImage: "globe") { web = true }
            ForEach($sources) { $source in
                GroupBox {
                    VStack(alignment: .leading) {
                        HStack {
                            if source.reference != nil || source.web != nil {
                                Label(source.title, systemImage: "link").lineLimit(2)
                                Spacer()
                            } else { TextField("来源名称与版本", text: $source.title) }
                            Button("移除", systemImage: "trash") {
                                let id = source.id
                                sources.removeAll { $0.id == id }
                                if sources.isEmpty { sources = [.init()] }
                            }
                                .disabled(sources.count == 1 && source.reference == nil && source.web == nil)
                        }
                        if source.reference != nil || source.web != nil {
                            if let origin = source.web {
                                Text(verbatim: origin.url.absoluteString).font(.caption).textSelection(.enabled)
                            }
                            if hideLinked && source.reference != nil { Text("重新验证后可查看") }
                            else { Text(verbatim: source.text).textSelection(.enabled) }
                        } else { TextEditor(text: $source.text).font(.body).frame(minHeight: 100) }
                        Text("\(source.text.utf8.count) / 24,000 字节").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Button("添加来源", systemImage: "plus") { sources.append(.init()) }.disabled(sources.count >= 8)
        }
        .sheet(isPresented: $web) { ResearchWebView(sources: $sources, suggestion: suggestion) }
        .sheet(isPresented: $browsing) {
            if let scope { ResearchKnowledgeView(scope: scope, sources: $sources, suggestion: suggestion) }
        }
    }
}

private extension View {
    @ViewBuilder
    func researchPanelSize(width: CGFloat, height: CGFloat? = nil) -> some View {
        #if os(macOS)
        frame(width: width, height: height)
        #else
        frame(maxWidth: width)
        #endif
    }
}

#if os(iOS)
private struct ResearchExportFile: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    var data: Data
    var name: String
    var type: UTType { UTType(filenameExtension: (name as NSString).pathExtension) ?? .data }

    init(data: Data, name: String) {
        self.data = data
        self.name = name
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(data: data, name: configuration.file.preferredFilename ?? "Research")
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
#endif
