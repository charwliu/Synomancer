import SwiftUI

struct ReaderKnowledgeQuestionView: View {
    private typealias Destination = ReaderKnowledgeQuestion.Destination
    private struct Model: Identifiable {
        let id: Destination
        let title: String
    }

    private struct DisplayTurn: Identifiable {
        let id: Int
        let question: String
        let answer: String
    }

    let account: UUID
    let scope: UUID
    let base: ReaderKnowledgeBase
    let query: String
    let filter: ReaderKnowledgeFilter
    let results: ReaderKnowledgeResults
    var embedded = false
    let open: (ReaderKnowledgeHit) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var models = [Model]()
    @State private var historyIDs = [UUID]()
    @State private var clearing = false
    @State private var destination: Destination?
    @State private var question = ""
    @State private var followUp = ""
    @State private var saving = false
    @State private var selection = Set<UUID>()
    @State private var preview: ReaderKnowledgeQuestion?
    @State private var answer: ReaderKnowledgeQuestion.Answer?
    @State private var expanded: Int?
    @State private var issue: String?
    @State private var loading = true
    @State private var work: Task<Void, Never>?
    private let cloud = ReaderCloudController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            questionHeader
            Text(verbatim: "\(base.name) · 检索词「\(preview?.query ?? query)」· \(preview?.coverage.count ?? results.coverage.count) 项资料")
                .font(.callout).lineLimit(2)
            if let issue { Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled) }
            if let preview { endpoint(preview.destination) }
            ChatPanel {
                if let preview {
                    if let answer {
                        reply(answer, request: preview)
                    } else {
                        confirmation(preview)
                    }
                } else {
                    sourceSelection
                }
            } composer: {
                if let preview {
                    if let answer {
                        followUpComposer(answer, request: preview)
                    } else {
                        confirmSend(preview)
                    }
                } else {
                    draftComposer
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: embedded ? nil : 560, idealWidth: embedded ? nil : 680,
               minHeight: embedded ? nil : 520, idealHeight: embedded ? nil : 650)
        #endif
        .interactiveDismissDisabled(work != nil)
        .sheet(isPresented: $saving) {
            if let preview, let answer {
                KnowledgeAnswerSaveView(request: preview, answer: answer)
            }
        }
        .confirmationDialog("清空本机此库的问答历史？已保存的笔记保留。", isPresented: $clearing) {
            Button("清空历史", role: .destructive) {
                run {
                    try await ReaderLibrary.shared.clearKnowledgeHistory(scope: scope, base: base.id)
                    historyIDs = []
                    preview = nil
                    answer = nil
                }
            }
        }
        .task {
            historyIDs = (try? await ReaderLibrary.shared.knowledgeHistory(scope: scope, base: base.id)) ?? []
            await discover()
        }
        .onDisappear { work?.cancel() }
        .onChange(of: results.hits.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .onChange(of: cloud.libraryRevision) {
            work?.cancel()
            if !embedded { dismiss() }
        }
    }

    private var questionHeader: some View {
        ChatPanelHeader { Text("知识库问答") } tools: {
            if !historyIDs.isEmpty {
                Menu("本机历史（\(historyIDs.count)）", systemImage: "clock.arrow.circlepath") {
                    ForEach(historyIDs.indices, id: \.self) { i in
                        Button(i == 0 ? "最近一轮" : "此前第 \(i) 轮") { restore(historyIDs[i]) }
                    }
                    Divider()
                    Button("清空本库问答历史", role: .destructive) { clearing = true }
                }
                .labelStyle(.iconOnly)
                .disabled(work != nil)
            }
            if work != nil {
                ProgressView().controlSize(.small)
                if preview == nil || answer != nil { Button("取消") { work?.cancel() } }
            } else {
                if preview != nil {
                    Button(answer == nil ? "修改" : "重新提问") {
                        preview = nil
                        expanded = nil
                        answer = nil
                        issue = nil
                    }
                }
                if !embedded { Button("完成") { dismiss() } }
            }
        }
        .buttonStyle(.borderless)
    }

    private func restore(_ id: UUID) {
        run {
            preview = nil
            answer = nil
            followUp = ""
            let saved = try await ReaderLibrary.shared.restoreKnowledgeAnswer(scope: scope, base: base.id, id: id)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            preview = saved.0
            answer = saved.1
        }
    }

    private var sourceSelection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading {
                ProgressView("读取可用模型…")
            } else if models.isEmpty {
                Text("没有可用模型。可返回继续全文检索，或在设置中配置模型。")
            }
            if let destination { endpoint(destination) }
            if results.hits.isEmpty {
                Text(embedded ? "先检索知识库，再在这里勾选片段。" : "本页面可恢复本库历史。请返回检索并选择片段以开始新对话。")
                    .font(.callout)
            }
            List {
                coverage
                ForEach(results.hits) { hit in
                    Toggle(isOn: Binding(get: { selection.contains(hit.id) }, set: { selected in
                        if selected { selection.insert(hit.id) } else { selection.remove(hit.id) }
                    })) {
                        VStack(alignment: .leading) {
                            Text(verbatim: hit.title).bold()
                            Text(verbatim: hit.text)
                        }
                    }.disabled(selection.count >= ReaderKnowledgeQuestion.limit && !selection.contains(hit.id))
                }
            }
        }
    }

    private var draftComposer: some View {
        ChatComposer(text: $question, prompt: "Message", inputDisabled: work != nil,
                     action: .init(title: "预览发送内容", systemImage: "doc.text.magnifyingglass", showsTitle: !embedded,
                                   enabled: work == nil && destination != nil && !selection.isEmpty && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                   perform: previewQuestion)) {
            Text("已选 \(selection.count) / \(ReaderKnowledgeQuestion.limit) 个片段").font(.caption).foregroundStyle(.secondary)
        } tools: {
            if !results.hits.isEmpty {
                Menu("从所选资料生成建议…", systemImage: "text.badge.plus") {
                    Button("段落草稿") { question = "根据材料写一段可供修订的正文，区分事实与推断，逐段注明出处。" }
                    Button("术语与分歧") { question = "提取术语，逐一对照各来源的定义、适用条件和分歧，分别标注出处。" }
                    Button("卡片候选") { question = "每张卡片只写一个观点，给出标题、论据、限制及原文出处，作为待确认候选。" }
                    Button("写作大纲") { question = "按论点、证据、反例和待查问题组织写作大纲，每个要点标注出处。" }
                }
                .labelStyle(.iconOnly)
                .disabled(work != nil)
            }
            Spacer(minLength: 4)
            if !models.isEmpty {
                ChatModelMenu(models: models, title: { $0.title },
                              summary: models.first { $0.id == destination }?.title, compact: true) { model in
                    destination = model.id
                }
                .disabled(work != nil)
            }
        }
    }

    private func previewQuestion() {
        guard work == nil, let destination else { return }
        do {
            issue = nil
            preview = try .init(scope: scope, base: base, query: query, filter: filter,
                                hits: results.hits.filter { selection.contains($0.id) }, coverage: results.coverage,
                                destination: destination, question: question)
        } catch { issue = error.localizedDescription }
    }

    private var coverage: some View {
        DisclosureGroup("检索覆盖与缺口") {
            let lines = preview?.coverage ?? results.coverage
            ForEach(lines.indices, id: \.self) { Text(verbatim: lines[$0]) }
        }
    }

    private func endpoint(_ value: Destination) -> some View {
        VStack(alignment: .leading) {
            Text(verbatim: value.model).font(.headline)
            Text(verbatim: value.endpoint?.absoluteString ?? "KernStride · 本机进程内")
                .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }

    private func confirmation(_ request: ReaderKnowledgeQuestion) -> some View {
        VStack(alignment: .leading) {
            Text(request.destination.endpoint == nil ? "以下内容在本机处理。" : "确认后将向上方端点发送系统说明、问题和所选原文。")
            List {
                coverage
                Section("问题") { Text(verbatim: request.question) }
                if !request.history.isEmpty {
                    Section("将一并发送的历史对话") {
                        ForEach(request.history.indices, id: \.self) { index in
                            Text(verbatim: request.history[index].question + "\n" + request.history[index].answer)
                        }
                    }
                }
                Section("所选原文 · \(request.hits.count) 个片段") {
                    ForEach(request.hits.indices, id: \.self) { index in
                        passage(request.hits[index], number: index + 1)
                    }
                }
                DisclosureGroup("查看完整消息") {
                    Text(verbatim: ReaderKnowledgeQuestion.instruction).textSelection(.enabled)
                    Text(verbatim: request.payload).textSelection(.enabled)
                }
            }
        }
    }

    private func confirmSend(_ request: ReaderKnowledgeQuestion) -> some View {
        Group {
            if let work {
                ChatComposerAction(title: "Stop Generating", systemImage: "stop.fill", showsTitle: true, perform: work.cancel)
            } else {
                ChatComposerAction(title: request.destination.endpoint == nil ? "确认并在本机生成" : "确认发送到此端点",
                                   systemImage: "arrow.up", showsTitle: true) {
                    run {
                        let response = try await request.answer(in: .shared) { frozen in
                            try await generate(frozen)
                        }
                        guard account == cloud.libraryRevision else { return }
                        answer = response
                        try await ReaderLibrary.shared.rememberKnowledgeAnswer(request, answer: response)
                        historyIDs = try await ReaderLibrary.shared.knowledgeHistory(scope: scope, base: base.id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func passage(_ hit: ReaderKnowledgeHit, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "[[S\(number)]] \(hit.title)").bold()
            if case .web = hit.reference.entry.member {
                Text(verbatim: hit.reference.label).font(.caption).textSelection(.enabled)
            }
            Text(verbatim: "修订 · \(hit.reference.revision)").font(.caption).foregroundStyle(.secondary).lineLimit(3)
            Text(verbatim: hit.text).textSelection(.enabled)
        }
    }

    private func reply(_ response: ReaderKnowledgeQuestion.Answer, request: ReaderKnowledgeQuestion) -> some View {
        var turns = request.history.enumerated().map { index, turn in
            DisplayTurn(id: index, question: turn.question, answer: turn.answer)
        }
        turns.append(.init(id: turns.count, question: request.question, answer: response.markdown))
        return ChatTranscript(items: turns) { turn in
            VStack(alignment: .leading, spacing: 8) {
                ChatMessageRow(isUser: true) { Text(verbatim: turn.question).textSelection(.enabled) }
                ChatMessageRow(isUser: false) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: turn.answer).textSelection(.enabled)
                        if turn.id == request.history.count { replySources(response, request: request) }
                    }
                }
            }
        }
        .disabled(work != nil)
    }

    @ViewBuilder
    private func replySources(_ response: ReaderKnowledgeQuestion.Answer, request: ReaderKnowledgeQuestion) -> some View {
        if response.review.mismatched { Text("引文与原文不符，相关出处已停用。").foregroundStyle(.orange) }
        if response.review.unsupported { Text("部分回答缺少原文依据。").foregroundStyle(.orange) }
        DisclosureGroup("本轮范围与原修订") {
            Text(request.filter.kind?.rawValue ?? "全部来源")
            if request.filter.ocrOnly { Text("仅 OCR") }
            if let tag = request.filter.tag { Text(verbatim: "标签 " + tag.uuidString) }
            if let state = request.filter.state { Text(state.rawValue) }
            coverage
            ForEach(request.hits.indices, id: \.self) { i in passage(request.hits[i], number: i + 1) }
        }
        if !response.review.numbers.isEmpty {
            Text("核对出处 · 编号有效不代表结论已证实").font(.caption).foregroundStyle(.secondary)
            ForEach(response.review.numbers, id: \.self) { number in
                let hit = request.hits[number - 1]
                Button("查看 [[S\(number)]] 原文") {
                    run {
                        try await ReaderLibrary.shared.validateKnowledgeQuestion(request)
                        guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                        expanded = number
                    }
                }
                .buttonStyle(.borderless)
                if expanded == number {
                    passage(hit, number: number)
                    Button("打开来源") {
                        open(hit)
                        if !embedded { dismiss() }
                    }
                }
            }
        }
    }

    private func followUpComposer(_ response: ReaderKnowledgeQuestion.Answer, request: ReaderKnowledgeQuestion) -> some View {
        let modelAvailable = models.contains { $0.id == request.destination }
        return ChatComposer(text: $followUp, prompt: "Message", inputDisabled: work != nil,
                            action: .init(title: "预览追问和历史消息", systemImage: "doc.text.magnifyingglass", showsTitle: !embedded,
                                          enabled: work == nil && modelAvailable && !followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            do {
                let next = try ReaderKnowledgeQuestion(scope: scope, base: request.base, query: request.query, filter: request.filter,
                    hits: request.hits, coverage: request.coverage, destination: request.destination,
                    question: followUp, history: request.history + [.init(question: request.question, answer: response.markdown)])
                preview = next
                answer = nil
                expanded = nil
                followUp = ""
                issue = nil
            } catch { issue = error.localizedDescription }
        }) {
            if !loading && !modelAvailable {
                Text("原模型或端点不可用。请重新提问并预览新范围。").foregroundStyle(.orange)
            } else {
                Text("继续使用相同片段与模型").font(.caption).foregroundStyle(.secondary)
            }
        } tools: {
            Button("预览保存到笔记…", systemImage: "square.and.pencil") { saving = true }
                .labelStyle(.iconOnly)
                .disabled(work != nil)
            Spacer(minLength: 4)
        }
    }

    private func discover() async {
        var choices = [Model]()
        #if os(macOS)
        if let local = try? await LocalChatService.shared.models(cache: SpeechCacheAccess.configuration()) {
            for model in local {
                choices.append(.init(id: .init(model: model.id, serviceID: nil, endpoint: nil),
                                     title: "KernStride · " + model.id))
            }
        }
        #endif
        do { choices += try externalModels() }
        catch { issue = error.localizedDescription }
        guard !Task.isCancelled, account == cloud.libraryRevision else { return }
        models = choices
        destination = choices.first?.id
        loading = false
    }

    private func externalModels() throws -> [Model] {
        var choices = [Model]()
        for service in try OpenAIServices.load() where service.enabled {
            let baseURL = try OpenAIConfiguration.normalizedBaseURL(service.baseURL)
            #if os(iOS)
            if let host = baseURL.host, OpenAIConfiguration.isLoopbackHost(host) { continue }
            #endif
            let url = baseURL.appendingPathComponent(OpenAIConfiguration.generationPath(useResponses: service.useResponses))
            for model in service.modelIDs {
                choices.append(.init(id: .init(model: model, serviceID: service.id, endpoint: url),
                                     title: service.name + " · " + model))
            }
        }
        return choices
    }

    private func generate(_ request: ReaderKnowledgeQuestion) async throws -> String {
        let target = request.destination
        func validateTarget() throws {
            try Task.checkCancellation()
            guard account == cloud.libraryRevision else { throw ReaderFailure.cloudAccountChanged }
            if target.endpoint != nil, try !externalModels().contains(where: { $0.id == target }) {
                throw ReaderKnowledgeError("服务、模型或端点已变化，请重新打开问答。")
            }
        }
        try validateTarget()
        let result = try await ChatGenerationService.generate(
            modelID: target.model, provider: target.endpoint == nil ? .kernstride : .openai,
            messages: [.init(role: "system", content: ReaderKnowledgeQuestion.instruction),
                       .init(role: "user", content: request.payload)],
            openAIServiceID: target.serviceID, expectedGenerationEndpoint: target.endpoint,
            temperature: 0, maxLocalTokens: LocalChatOutputLimit.load(), reuseLocalPromptCache: false,
            onUpdate: { _, _ in })
        try validateTarget()
        guard result.finishReason != "length" else { throw ReaderKnowledgeError("回答被截断，请缩小范围后重试。") }
        return result.text
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        issue = nil
        expanded = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }
}

private struct KnowledgeAnswerSaveView: View {
    let request: ReaderKnowledgeQuestion
    let answer: ReaderKnowledgeQuestion.Answer
    @Environment(\.dismiss) private var dismiss
    @State private var notes = [ReaderNoteRevision]()
    @State private var selected: UUID?
    @State private var note = UUID()
    @State private var revision = UUID()
    @State private var busy = false
    @State private var issue: String?
    private var target: ReaderNoteRevision? { notes.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading) {
            Picker("保存到", selection: $selected) {
                Text("新建普通笔记").tag(nil as UUID?)
                ForEach(notes) { Text(verbatim: $0.title).tag(Optional($0.id)) }
            }
            Text("普通笔记可能同步。回答按纯文本保存，保留来源清单。本机可重新核对出处。").foregroundStyle(.secondary)
            ScrollView { Text(verbatim: request.noteText(answer, target: target)).textSelection(.enabled) }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("确认保存") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await ReaderLibrary.shared.saveKnowledgeAnswer(request, answer: answer, target: target,
                                                                               note: note, revision: revision)
                            dismiss()
                        } catch { issue = error.localizedDescription }
                    }
                }
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy).padding()
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 420)
        #endif
        .task {
            do { notes = try await ReaderLibrary.shared.answerTargets(scope: request.scope) }
            catch { issue = error.localizedDescription }
        }
    }
}

struct KnowledgeNoteSourcesView: View {
    let library: ReaderLibrary
    let revision: ReaderNoteRevision
    @State private var sources = [ReaderKnowledgeQuestion.NoteSources]()
    @State private var jump: ReaderKnowledgeJump?
    @State private var error: String?
    @State private var scope: UUID?
    private let cloud = ReaderCloudController.shared

    var body: some View {
        VStack(alignment: .leading) {
            if !sources.isEmpty {
                Menu("核对知识库回答出处") {
                    ForEach(sources.indices, id: \.self) { i in
                        ForEach(sources[i].links, id: \.number) { link in
                            Button("回答 \(i + 1) · S\(link.number) · 原修订 \(link.reference.revision.prefix(10))") {
                                guard let scope else { return }
                                let account = cloud.libraryRevision
                                Task {
                                    do {
                                        let value = try await library.knowledgeNoteLocation(scope: scope, link: link)
                                        guard account == cloud.libraryRevision else { return }
                                        jump = .init(location: value, scope: scope, account: account)
                                    } catch { self.error = "原文不可用或授权已变化。" }
                                }
                            }
                        }
                    }
                }
            }
        }
        .task(id: cloud.libraryRevision) {
            jump = nil
            sources = []
            guard let key = try? await library.researchLocation().scope,
                  let found = try? await library.knowledgeNoteSources(scope: key, note: revision.noteID, markdown: revision.markdown),
                  !Task.isCancelled else { return }
            scope = key
            sources = found
        }
        .sheet(item: $jump) { $0 }
        .alert("无法定位出处", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("关闭") { error = nil }
        } message: { Text(error ?? "") }
    }
}
