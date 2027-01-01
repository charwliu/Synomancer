import SwiftUI

extension ReaderKnowledgeBase.Member {
    var paraMember: ReaderPARA.Member? {
        switch self {
        case .web: nil
        case .note(let id): .note(id)
        case .book(let id, let generation): .book(.init(bookID: id, number: generation))
        }
    }
}

struct ReaderKnowledgeFilters: View {
    let scope: UUID
    let base: ReaderKnowledgeBase
    @Binding var filter: ReaderKnowledgeFilter
    @State private var tags = [ReaderNoteTag]()
    @State private var tagError = false

    private var summary: String {
        var parts = [filter.kind?.rawValue ?? "全部来源", filter.state?.rawValue ?? "全部状态"]
        if let tag = filter.tag { parts.append(tags.first { $0.id == tag }?.name ?? "标签不可用") }
        if filter.ocrOnly { parts.append("仅 OCR") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack {
            Menu {
                Picker("资料类型", selection: $filter.kind) {
                    Text("全部来源").tag(ReaderKnowledgeFilter.Kind?.none)
                    ForEach(ReaderKnowledgeFilter.Kind.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }
                Picker("索引状态", selection: $filter.state) {
                    Text("全部状态").tag(ReaderKnowledgeCoverage.State?.none)
                    ForEach(ReaderKnowledgeCoverage.State.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                }
                Picker("笔记标签", selection: $filter.tag) {
                    Text("不限标签").tag(UUID?.none)
                    if let selected = filter.tag, !tags.contains(where: { $0.id == selected }) {
                        Text("标签不可用").tag(Optional(selected))
                    }
                    ForEach(tags) { tag in Text(verbatim: tag.name).tag(Optional(tag.id)) }
                }.disabled(tags.isEmpty && filter.tag == nil)
                Toggle("仅检索 PDF 的 OCR 文字", isOn: $filter.ocrOnly)
            } label: {
                Label("检索范围", systemImage: "line.3.horizontal.decrease.circle")
            }.fixedSize()
            Text(verbatim: summary).font(.callout).lineLimit(2)
            if tagError { Text("标签读取失败").foregroundStyle(.orange) }
            Spacer()
            if filter != .init() { Button("重置") { filter = .init() } }
        }
        .task(id: base.id) {
            tags = []
            tagError = false
            do {
                let values = try await ReaderLibrary.shared.knowledgeTags(scope: scope, base: base)
                try Task.checkCancellation()
                tags = values
            } catch is CancellationError {}
            catch { if !Task.isCancelled { tagError = true } }
        }
        .onChange(of: filter.ocrOnly) {
            if filter.ocrOnly { filter.kind = .book; filter.tag = nil }
        }
        .onChange(of: filter.tag) {
            if filter.tag != nil {
                filter.ocrOnly = false
                if filter.kind == .web || filter.kind == .book { filter.kind = nil }
            }
        }
        .onChange(of: filter.kind) {
            if filter.kind != .book { filter.ocrOnly = false }
            if filter.kind == .web || filter.kind == .book { filter.tag = nil }
        }
    }
}

struct ReaderKnowledgeView: View {
    static var supported: Bool {
        #if os(macOS)
        true
        #else
        UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }
    let account: UUID
    let initialBaseID: UUID?
    let selectionChanged: (UUID?) -> Void
    var startsNew = false
    let drafts: ReaderShelfDrafts
    let open: (ReaderPARA.Destination) -> Void
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.openReaderPARA) private var openPARA
    @State private var scope: UUID?
    @State private var bases = [ReaderKnowledgeBase]()
    @State private var baseQuery = ""
    @AppStorage("reader.knowledge.grid") private var grid = false
    @State private var items = [ReaderKnowledgeItem]()
    @State private var base: ReaderKnowledgeBase?
    @State private var showingBaseDetail = false
    @State private var editing = false
    @State private var name = ""
    @State private var members = Set<ReaderKnowledgeBase.Member>()
    @State private var deleting = false
    @State private var importing = false
    @State private var page: ReaderWebSnapshot?
    @State private var jump: ReaderKnowledgeJump?
    @State private var revisionTarget: SnapshotRevisionTarget?
    @State private var query = ""
    @State private var choosingCollection = false
    @State private var exporting = false
    @State private var showsInspector = false
    @State private var inspectorSection: ReaderInspectorSection = .details
    @State private var searchFilter = ReaderKnowledgeFilter()
    @State private var results: ReaderKnowledgeResults?
    @State private var coverage = [UUID: ReaderKnowledgeCoverage]()
    @State private var refresh = UUID()
    @State private var queue = [ReaderLibrary.IndexWork]()
    @State private var indexTask: Task<Void, Never>?
    @State private var indexing: UUID?
    @State private var progress = ""
    @State private var issue: String?
    @State private var work: Task<Void, Never>?

    private var shelfSearch: ReaderWorkspaceSearch {
        .init(prompt: "Search Knowledge Bases", text: $baseQuery, identifier: "ReaderKnowledgeSearch")
    }

    var body: some View {
        Group {
            #if os(iOS)
            workspace.searchable(text: shelfSearch.text, prompt: Text(shelfSearch.prompt))
            #else
            workspace
            #endif
        }
        .toolbar {
            ReaderWorkspaceToolbar(
                search: shelfSearch,
                knowledgeIsLocal: true,
                backup: .init(title: "导出知识库目录", icon: "externaldrive", enabled: canEditSelectedBase) {
                    exporting = true
                },
                select: .init(title: "多选知识库成员", icon: "checkmark.circle", enabled: canEditSelectedBase) { edit() },
                display: .display(grid: grid) { grid.toggle() }
            ) {
                Button("新建知识库", systemImage: "plus") {
                    select(nil)
                    edit()
                }
                .disabled(scope == nil || editing || indexTask != nil || work != nil)
            } filters: {
                Button("刷新", systemImage: "arrow.clockwise", action: refreshBases)
                    .disabled(editing || indexTask != nil || work != nil)
            } inspector: {
                Button("知识库详情与 AI", systemImage: "sidebar.trailing") { showsInspector.toggle() }
                    .accessibilityValue(showsInspector ? "Shown" : "Hidden")
            }
        }
        .readerWorkspaceInspector(isPresented: $showsInspector) { knowledgeInspector }
    }

    private var canEditSelectedBase: Bool { base != nil && !editing && indexTask == nil && work == nil }

    private var knowledgeInspector: some View {
        ReaderInspectorPanel(title: "知识库详情与 AI", selection: $inspectorSection) {
            if editing {
                ContentUnavailableView("完成编辑后查看知识库", systemImage: "books.vertical")
            } else if inspectorSection == .ai {
                if let base, let scope {
                    ReaderKnowledgeQuestionView(account: account, scope: scope, base: base, query: query,
                                                filter: searchFilter, results: results ?? .init(), embedded: true) { hit in
                        #if os(iOS)
                        showsInspector = false
                        #endif
                        show(hit.reference.entry.member, hit: hit)
                    }
                    .id([base.id.uuidString, String(base.revision)])
                } else {
                    ApplicationEntry(chatDetailOnly: true)
                }
            } else if let base {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(verbatim: base.name).font(.headline)
                        LabeledContent("成员", value: base.entries.count.formatted())
                        LabeledContent("修订", value: base.revision.formatted())
                        Button("导出知识库目录", systemImage: "square.and.arrow.up") { exporting = true }
                            .disabled(!canEditSelectedBase)
                    }
                    .padding()
                }
            } else {
                ContentUnavailableView("选择知识库", systemImage: "books.vertical")
            }
        }
        .accessibilityIdentifier("LibraryKnowledgeInspector")
    }

    private func openQuestions() {
        inspectorSection = .ai
        showsInspector = true
    }

    private var workspace: some View {
        ReaderWorkspaceColumns(showsDetail: editing || showingBaseDetail) {
            baseList.disabled(editing || indexTask != nil)
        } detail: { split in
            if editing || base != nil {
                basePane(split: split)
            } else {
                ContentUnavailableView("选择知识库", systemImage: "books.vertical")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .disabled(work != nil)
        .task {
            guard scope == nil else { return }
            run {
                try await reload()
                if let index = drafts.knowledge.lastIndex(where: {
                    startsNew ? $0.base == nil : (initialBaseID != nil && initialBaseID == $0.base?.id)
                }) {
                    let saved = drafts.knowledge.remove(at: index)
                    base = saved.base
                    name = saved.name
                    members = saved.members
                    editing = true
                } else if startsNew {
                    edit()
                } else if let initialBaseID {
                    select(bases.first { $0.id == initialBaseID })
                }
            }
        }
        .onDisappear {
            if editing, account == cloud.libraryRevision {
                drafts.knowledge.removeAll { $0.base?.id == base?.id }
                drafts.knowledge.append((base, name, members))
            }
            work?.cancel()
            indexTask?.cancel()
        }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); indexTask?.cancel() }
        .onChange(of: base?.id) { _, id in selectionChanged(id) }
        .onChange(of: baseQuery) { if !editing { showingBaseDetail = false } }
        .onChange(of: query) { results = nil }
        .onChange(of: searchFilter) { results = nil }
        .sheet(isPresented: $choosingCollection) {
            if let base, let scope {
                ReaderKnowledgeCollectionView(account: account, scope: scope, base: base) { updated in
                    select(updated)
                    run { try await reload() }
                }
            }
        }
        .sheet(isPresented: $exporting) {
            if let base, let scope {
                ReaderKnowledgeExportView(account: account, scope: scope, base: base)
            }
        }
        .sheet(item: $jump) { $0 }
        .sheet(item: $page) { ReaderSnapshotView(page: $0, scope: scope) }
        .sheet(item: $revisionTarget) { target in
            if let scope {
                ReaderSnapshotImport(scope: scope, account: account, target: target) { _, updated in
                    if let updated { select(updated) }
                    run { try await reload() }
                }
            }
        }
        .sheet(isPresented: $importing) {
            if let scope {
                ReaderSnapshotImport(scope: scope, account: account) { snapshots, _ in
                    for snapshot in snapshots { members.insert(.web(snapshot.id)) }
                    run { try await reload() }
                }
            }
        }
        .confirmationDialog("删除知识库？", isPresented: $deleting, presenting: base) { value in
            Button("删除知识库", role: .destructive) {
                run {
                    guard let scope else { return }
                    try await library.deleteKnowledge(scope: scope, base: value)
                    select(nil)
                    try await reload()
                }
            }
        } message: { value in
            Text("将删除“\(value.name)”和 \(value.entries.count) 条成员关系。保留所有原始资料和其他知识库。")
        }
    }

    private var matchingBases: [ReaderKnowledgeBase] {
        let term = baseQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return bases.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
    }

    private var baseList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("知识库").font(.headline)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 12)
            if !editing, base == nil, let issue {
                Text(verbatim: issue).foregroundStyle(.orange).padding(.horizontal, 12)
            }
            if bases.isEmpty && work == nil {
                ContentUnavailableView("还没有知识库", systemImage: "books.vertical")
            } else if matchingBases.isEmpty && !baseQuery.isEmpty {
                ContentUnavailableView.search(text: baseQuery)
            } else if grid {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], spacing: 8) {
                        ForEach(matchingBases) { value in
                            baseRow(value)
                                .padding(10)
                                .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
                                .background(value.id == base?.id ? Color.accentColor.opacity(0.16) : .clear,
                                            in: .rect(cornerRadius: 8))
                                .background(.quaternary, in: .rect(cornerRadius: 8))
                        }
                    }
                    .padding(.horizontal, 12)
                }
            } else {
                List(matchingBases) { baseRow($0) }
            }
        }
        .padding(.top, 12)
    }

    private func baseRow(_ value: ReaderKnowledgeBase) -> some View {
        ReaderWorkspaceSidebarRow(selected: value.id == base?.id, action: {
            if value.id != base?.id { select(value) }
            showingBaseDetail = true
        }) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: value.name).font(.headline).lineLimit(2)
                Text("\(value.entries.count) 个成员").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private func refreshBases() {
        run {
            try await reload()
            if let base {
                let updated = bases.first { $0.id == base.id }
                if updated != base { select(updated) }
            }
        }
    }

    private func basePane(split: Bool) -> some View {
        VStack(alignment: .leading) {
            HStack {
                if editing || (!split && base != nil) {
                    Button(editing ? "取消" : "返回") {
                        if editing { editing = false } else { select(nil) }
                        issue = nil
                    }
                }
                Text(editing ? "编辑知识库" : base?.name ?? "知识库").font(.headline).lineLimit(1)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
                if editing {
                    Button("保存") {
                        run {
                            guard let scope else { return }
                            let value = try await library.saveKnowledge(scope: scope, previous: base, name: name, members: members)
                            try await reload()
                            select(value)
                        }
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if editing {
                editor
            } else if let base {
                detail(base)
            }
        }
        .padding()
    }

    private var editor: some View {
        VStack(alignment: .leading) {
            TextField("知识库名称", text: $name)
            HStack {
                Text("已选 \(members.count) 项")
                Spacer()
                Button("添加网页…") { importing = true }
            }
            List {
                ForEach(items) { item in
                    membership(item.id, title: item.title)
                }
                ForEach(base?.entries ?? []) { entry in
                    if !items.contains(where: { $0.id == entry.member }) {
                        membership(entry.member, title: "不可用的来源 · " + entry.id.uuidString.prefix(8))
                    }
                }
            }
        }
    }

    private func membership(_ member: ReaderKnowledgeBase.Member, title: String) -> some View {
        Toggle(isOn: Binding(get: { members.contains(member) }, set: {
            if $0 { members.insert(member) } else { members.remove(member) }
        })) { Text(verbatim: title) }
    }

    @ViewBuilder
    private func baseActions(_ value: ReaderKnowledgeBase) -> some View {
        Button("问答历史", action: openQuestions)
        Button("从收藏加入…") { choosingCollection = true }
        if let openPARA { Button("加入 PARA 分组") { openPARA(.knowledge(value.id)) } }
        Button("导出目录…") { exporting = true }
        Button("删除", role: .destructive) { deleting = true }
    }

    private func detail(_ value: ReaderKnowledgeBase) -> some View {
        VStack {
            HStack {
                Button("编辑成员和名称") { edit() }
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    HStack { baseActions(value) }.fixedSize()
                    Menu("更多", systemImage: "ellipsis.circle") { baseActions(value) }
                }
            }.disabled(indexTask != nil)
            if indexTask != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(verbatim: progress)
                    Spacer()
                    Button("暂停") { indexTask?.cancel() }
                }
            } else if results == nil {
                HStack {
                    let ready = coverage.values.filter { $0.state == .ready || $0.state == .partial }.count
                    let missing = coverage.values.filter { $0.state == .unavailable }.count
                    Text("可检索 \(ready) · 待处理或未覆盖 \(value.entries.count - ready - missing) · 不可访问 \(missing) · OCR 可能不完整").font(.caption)
                    Spacer()
                    if !queue.isEmpty {
                        Button("续建索引（\(queue.count)）") { startQueue(value) }
                    }
                    Button("刷新状态") { refresh = UUID() }
                }
            }
            if let scope {
                ReaderKnowledgeFilters(scope: scope, base: value, filter: $searchFilter)
            }
            HStack {
                TextField("在本库检索", text: $query)
                Button("检索") {
                    run {
                        guard let scope else { return }
                        results = nil
                        let term = query, filter = searchFilter
                        let found = try await library.searchKnowledge(scope: scope, base: value, query: term, filter: filter)
                        try await library.rememberKnowledgeSearch(scope: scope, base: value, query: term, filter: filter)
                        guard !Task.isCancelled, account == cloud.libraryRevision, term == query, filter == searchFilter else { return }
                        results = found
                    }
                }.disabled(query.isEmpty)
                if let results, !results.hits.isEmpty {
                    Button("选片段提问…", action: openQuestions).disabled(indexTask != nil)
                }
                if results != nil { Button("查看成员") { query = ""; results = nil } }
            }
            List {
                if let results {
                    if !results.names.isEmpty {
                        Section("名称匹配 · 不作为正文证据") {
                            ForEach(results.names) { item in
                                Button { show(item.id) } label: { Text(verbatim: item.title) }
                            }
                        }
                    }
                    Section("覆盖范围") {
                        ForEach(results.coverage.indices, id: \.self) { Text(verbatim: results.coverage[$0]) }
                    }
                    Section("检索命中 \(results.hits.count) 条") {
                        ForEach(results.hits) { hit in
                            VStack(alignment: .leading) {
                                Button { show(hit.reference.entry.member, hit: hit) } label: { Text(verbatim: hit.title) }
                                Text(verbatim: hit.text).textSelection(.enabled)
                            }
                        }
                    }
                } else {
                    Section("成员 \(value.entries.count) 项") {
                        ForEach(value.entries) { entry in
                            if let item = items.first(where: { $0.id == entry.member }) {
                                memberRow(value, entry: entry, item: item)
                            } else { Text("来源不可用 · \(entry.id.uuidString.prefix(8))") }
                        }
                    }
                }
            }
        }
        .task(id: refresh) {
            guard let scope else { return }
            do {
                let fresh = try await library.knowledgeCoverage(scope: scope, base: value)
                guard !Task.isCancelled, account == cloud.libraryRevision, base == value else { return }
                let pending = try await library.pendingKnowledge(scope: scope, base: value, coverage: fresh)
                guard !Task.isCancelled, base == value else { return }
                coverage = fresh
                queue = pending
            } catch is CancellationError {}
            catch {
                guard !Task.isCancelled else { return }
                coverage = Dictionary(uniqueKeysWithValues: value.entries.map { ($0.id, .init(state: .unavailable)) })
                issue = error.localizedDescription
            }
        }
    }

    private func memberRow(_ value: ReaderKnowledgeBase, entry: ReaderKnowledgeBase.Entry,
                           item: ReaderKnowledgeItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { show(item.id) } label: { Text(verbatim: item.title) }
                .disabled(coverage[entry.id]?.state == .unavailable)
            if case .web(let id) = entry.member {
                Button("更新网页快照…") {
                    run {
                        guard let scope else { return }
                        let original = try await library.webSnapshot(scope: scope, id: id)
                        guard !Task.isCancelled, account == cloud.libraryRevision, base == value else { return }
                        revisionTarget = .init(base: value, entry: entry, original: original)
                    }
                }
            }
            if indexing == entry.id {
                Text("正在处理").font(.caption)
            } else if let info = coverage[entry.id] {
                Text(verbatim: info.summary).font(.caption).foregroundStyle(.secondary)
                if !info.revision.isEmpty {
                    Text("修订 · \(info.revision.suffix(12))").font(.caption2).foregroundStyle(.secondary)
                        .help(info.revision)
                }
                if info.canIndex {
                    HStack {
                        Button(info.state == .failed ? "重试" : info.state == .paused ? "继续" : "建立索引") {
                            start(value, entry, info)
                        }
                        if info.state == .paused || info.state == .failed {
                            Button("取消任务") { start(value, entry, info, discard: true) }
                        }
                    }.disabled(indexTask != nil)
                }
            } else {
                Text("正在核验来源…").font(.caption)
            }
        }.buttonStyle(.borderless)
    }

    private func startQueue(_ value: ReaderKnowledgeBase) {
        guard let scope, indexTask == nil, account == cloud.libraryRevision else { return }
        let jobs = queue
        progress = "核对索引队列…"
        issue = nil
        indexTask = Task {
            defer { indexTask = nil; refresh = UUID() }
            do {
                let failed = try await library.runKnowledgeIndex(scope: scope, base: value, work: jobs) { i, total in
                    await MainActor.run { progress = "索引成员 \(i)/\(total)" }
                }
                if failed > 0 { issue = "\(failed) 项未完成或已换版，请刷新后重试。" }
            } catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }

    private func start(_ value: ReaderKnowledgeBase, _ entry: ReaderKnowledgeBase.Entry,
                       _ info: ReaderKnowledgeCoverage, discard: Bool = false) {
        guard indexTask == nil, let scope, account == cloud.libraryRevision else { return }
        issue = nil
        indexing = entry.id
        progress = "正在核验来源…"
        indexTask = Task {
            defer {
                indexing = nil
                indexTask = nil
                refresh = UUID()
            }
            do {
                try await library.indexKnowledge(scope: scope, base: value, entry: entry,
                                                 revision: info.revision, discard: discard) { count, total in
                    try Task.checkCancellation()
                    await MainActor.run {
                        if indexing == entry.id { progress = "索引进度 \(count)/\(total)" }
                    }
                }
            } catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }

    private func show(_ member: ReaderKnowledgeBase.Member, hit: ReaderKnowledgeHit? = nil) {
        run {
            guard let scope else { return }
            if let hit {
                let location = try await library.knowledgeLocation(scope: scope, hit: hit)
                guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                jump = .init(location: location, scope: scope, account: account)
                return
            }
            if case .web(let id) = member {
                page = try await library.webSnapshot(scope: scope, id: id)
            } else if let source = member.paraMember {
                let destination = try await library.paraDestination(scope: scope, member: source)
                guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                open(destination)
            }
        }
    }

    private func edit() {
        name = base?.name ?? ""
        members = Set(base?.entries.map(\.member) ?? [])
        results = nil
        editing = true
    }

    private func select(_ value: ReaderKnowledgeBase?) {
        indexTask?.cancel()
        coverage = [:]
        refresh = UUID()
        queue = []
        base = value
        showingBaseDetail = value != nil
        if let value, let scope {
            Task {
                guard let prior = try? await library.knowledgeSearch(scope: scope, base: value),
                      base == value, query.isEmpty, searchFilter == .init(), account == cloud.libraryRevision else { return }
                query = prior.query
                searchFilter = prior.filter
            }
        }
        searchFilter = .init()
        editing = false
        query = ""
        results = nil
        issue = nil
    }

    private func reload() async throws {
        let key: UUID
        if let scope { key = scope } else { key = try await library.researchLocation().scope }
        let loaded = try await library.knowledgeCatalog(scope: key)
        guard account == cloud.libraryRevision, !Task.isCancelled else { throw CancellationError() }
        scope = key
        (bases, items) = loaded
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }
}

struct ReaderKnowledgeJump: View, Identifiable {
    let id = UUID()
    let location: ReaderLibrary.KnowledgeLocation
    let scope: UUID
    let account: UUID

    var body: some View {
        switch location {
        case .book(let prepared, let reference):
            ReaderCitedEditionView(presentation: .init(prepared: prepared, reference: reference,
                                                       library: .shared, account: account))
        case .note(let passage):
            ReaderCitedNoteView(passage: passage)
        case .web(let page, let match):
            ReaderSnapshotView(page: page, scope: scope, match: match)
        }
    }
}

struct ReaderSnapshotView: View {
    let page: ReaderWebSnapshot
    var scope: UUID?
    var match: NSRange?
    @State private var historical: ReaderWebSnapshot?
    @State private var previous: ReaderWebSnapshot?
    @State private var issue: String?
    private var displayed: ReaderWebSnapshot { historical ?? page }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(verbatim: displayed.title).font(.headline)
                Spacer()
                Button("完成") { dismiss() }
            }
            HStack {
                Text(displayed.extract == nil ? "整页或粘贴快照" : "段落快照").font(.caption)
                if let extract = displayed.extract {
                    Text("原页 \(extract.pageDigest.prefix(12)) · UTF-8 偏移 \(extract.offset)").font(.caption)
                }
                if let previous {
                    Button("上一修订") { historical = previous; self.previous = nil }
                }
                if historical != nil {
                    Button("返回打开的快照") { historical = nil; previous = nil }
                }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            ReaderSnapshotBody(page: displayed, match: historical == nil ? match : nil).id(displayed.id)
        }.padding()
        .task(id: displayed.id) {
            guard let scope else { return }
            issue = nil
            do {
                let value = try await ReaderLibrary.shared.previousWebSnapshot(scope: scope, id: displayed.id)
                try Task.checkCancellation()
                previous = value
            } catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 420)
        #endif
    }
}

private struct ReaderSnapshotBody: View {
    let page: ReaderWebSnapshot
    var match: NSRange?
    var body: some View {
        Text(verbatim: page.url.absoluteString).textSelection(.enabled)
        Text("\(page.fetched ? "网络抓取" : "手动录入") · \(page.captured.formatted())").foregroundStyle(.secondary)
        if let match {
            SnapshotMatchText(text: page.text, match: match)
        } else {
            ScrollView {
                Text(verbatim: page.text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }
    }
}

// Keep the complete plain text selectable, even for a single very long paragraph.
#if os(macOS)
private struct SnapshotMatchText: NSViewRepresentable {
    let text: String
    let match: NSRange

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.string = text
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .labelColor
        view.textStorage?.addAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.45), range: match)
        DispatchQueue.main.async { view.scrollRangeToVisible(match) }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}
}
#else
private struct SnapshotMatchText: UIViewRepresentable {
    let text: String
    let match: NSRange

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.text = text
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .label
        view.textStorage.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.45), range: match)
        DispatchQueue.main.async { view.scrollRangeToVisible(match) }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}
#endif

private struct SnapshotRevisionTarget: Identifiable {
    let base: ReaderKnowledgeBase
    let entry: ReaderKnowledgeBase.Entry
    let original: ReaderWebSnapshot
    var id: UUID { original.id }
}

private struct ReaderSnapshotImport: View {
    let scope: UUID
    let account: UUID
    var target: SnapshotRevisionTarget? = nil
    let saved: ([ReaderWebSnapshot], ReaderKnowledgeBase?) -> Void
    @State private var excerpts = false
    @State private var selected = Set<Int>()
    @State private var copies = false
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var title = ""
    @State private var text = ""
    @State private var preview: ReaderWebSnapshot?
    @State private var issue: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(target == nil ? "添加网页快照" : "更新网页快照").font(.headline)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
                Button("取消") { work?.cancel(); dismiss() }
            }
            Group {
                if let target {
                    Text("仅更新「\(target.base.name)」中的此成员。保留旧快照和既有引用，其他知识库不变。").font(.callout)
                    Text("原快照 · \(target.original.title) · \(target.original.captured.formatted())").font(.caption)
                } else {
                    Text("确认后快照保存在本机，即使取消编辑知识库也会保留。").font(.callout)
                }
                if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
                if let preview {
                    Text(verbatim: preview.title).font(.headline)
                    Text(verbatim: preview.url.absoluteString + " · " + preview.captured.formatted()).font(.caption)
                    if target == nil {
                        Toggle("只保存勾选段落（\(selected.count)/32）", isOn: $excerpts)
                        Toggle("保留同址相同内容的独立副本", isOn: $copies)
                    }
                    if excerpts {
                        let ranges = preview.passages()
                        List(ranges.indices, id: \.self) { index in
                            Toggle(isOn: Binding(get: { selected.contains(index) }, set: { enabled in
                                if enabled { selected.insert(index) } else { selected.remove(index) }
                            })) { Text(verbatim: String(preview.text[ranges[index]])) }
                            .disabled(selected.count >= 32 && !selected.contains(index))
                        }
                    } else { ReaderSnapshotBody(page: preview) }
                    HStack {
                        Button("返回") { self.preview = nil; issue = nil; selected = []; excerpts = false }
                        Spacer()
                        Button(target == nil ? (excerpts ? "保存所选段落" : "确认保存整页") : "确认新修订") {
                            run {
                                let updated: ReaderKnowledgeBase?
                                let pages: [ReaderWebSnapshot]
                                if let target {
                                    pages = [preview]
                                    updated = try await ReaderLibrary.shared.reviseWebSnapshot(
                                        scope: scope, base: target.base, entry: target.entry, page: preview)
                                } else {
                                    let batch = try excerpts ? preview.fragments(selected) : [preview]
                                    pages = try await ReaderLibrary.shared.captureWeb(scope: scope, pages: batch, keepCopies: copies)
                                    updated = nil
                                }
                                guard account == ReaderCloudController.shared.libraryRevision, !Task.isCancelled else { return }
                                saved(pages, updated)
                                dismiss()
                            }
                        }
                    }
                } else {
                    TextField("公开 HTTPS 网址", text: $address).disabled(target != nil)
                    TextField("标题", text: $title)
                    Button(target == nil ? "联网获取静态正文并预览" : "重新获取静态正文并预览") {
                        run {
                            let url = try ReaderWebSnapshot.publicURL(address.trimmingCharacters(in: .whitespacesAndNewlines))
                            let response = try await ResearchWeb.fetch(url, search: false)
                            try Task.checkCancellation()
                            preview = try ReaderWebSnapshot(address: url.absoluteString, title: title.isEmpty ? url.host() ?? "" : title,
                                                            text: response.text, captured: response.fetched, fetched: true)
                        }
                    }
                    Text("手动粘贴静态正文").font(.callout)
                    TextEditor(text: $text).border(.secondary)
                    Button("预览粘贴内容") {
                        run { preview = try ReaderWebSnapshot(address: address, title: title, text: text) }
                    }.disabled(text.isEmpty)
                }
            }.disabled(work != nil)
        }
        .padding()
        .interactiveDismissDisabled(work != nil)
        .onAppear {
            if let target, address.isEmpty {
                address = target.original.url.absoluteString
                title = target.original.title
            }
        }
        .onDisappear { work?.cancel() }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 440)
        #endif
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == ReaderCloudController.shared.libraryRevision else { return }
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }
}
