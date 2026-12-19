import SwiftUI

struct ResearchKnowledgeView: View {
    let scope: UUID
    @Binding var sources: [ResearchRun.Source]
    @Environment(\.dismiss) private var dismiss
    @State private var bases: [ReaderKnowledgeBase] = []
    @State private var items: [ReaderKnowledgeItem] = []
    @State private var selected: UUID?
    @State private var editing = false
    @State private var name = ""
    @State private var members: Set<ReaderKnowledgeBase.Member> = []
    @State private var filter = ""
    var suggestion = ""
    @State private var query = ""
    @State private var searchFilter = ReaderKnowledgeFilter()
    @State private var results: ReaderKnowledgeResults?
    @State private var jump: ReaderKnowledgeJump?
    @State private var error: String?
    @State private var busy = false
    @State private var deleting = false
    #if os(macOS)
    @State private var paraRequest: ReaderPARAView.Request?
    @Environment(\.openWindow) private var openWindow
    #endif

    private var base: ReaderKnowledgeBase? { bases.first { $0.id == selected } }
    private var unavailable: [ReaderKnowledgeBase.Entry] {
        let ids = Set(items.map(\.id))
        return (base?.entries ?? []).filter { !ids.contains($0.member) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("本机知识库", systemImage: "books.vertical").font(.title2.bold())
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                #if os(macOS)
                Menu("PARA 分组") {
                    Button("查看全部分组") { paraRequest = .init(member: nil, scope: scope) }
                    if let base {
                        Button("将当前知识库加入分组…") { paraRequest = .init(member: .knowledge(base.id), scope: scope) }
                    }
                }.fixedSize().disabled(editing)
                #endif
                Button("完成") { dismiss() }.disabled(editing)
            }
            if let error { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
            if editing {
                editor
            } else {
                browser
            }
        }
        .disabled(busy)
        .padding(20)
        #if os(macOS)
        .frame(width: 700, height: 550)
        #endif
        .interactiveDismissDisabled(busy || editing)
        .task { await reload(preferred: nil) }
        .confirmationDialog("删除知识库和成员关系？原书和笔记将保留，关联任务将无法继续使用这些来源。",
                            isPresented: $deleting, titleVisibility: .visible) {
            Button("删除知识库", role: .destructive) {
                if let base {
                    perform {
                        try await ReaderLibrary.shared.deleteKnowledge(scope: scope, base: base)
                        await reload(preferred: nil)
                    }
                }
            }
        }
        .sheet(item: $jump) { $0 }
        #if os(macOS)
        .sheet(item: $paraRequest) { request in
            ReaderPARAView(request: request, account: ReaderCloudController.shared.libraryRevision) { destination in
                let account = ReaderCloudController.shared.libraryRevision
                switch destination {
                case .knowledge(let base): perform { await reload(preferred: base.id) }
                case .note(let id):
                    ReaderLibraryPresentation.shared.enqueue(.note(id, account: account))
                    openWindow(id: "reader-library")
                case .book(let book):
                    ReaderLibraryPresentation.route(.book(book), for: book, account: account, using: openWindow)
                }
            }
        }
        #endif
        .onAppear { query = suggestion }
    }

    @ViewBuilder private var editor: some View {
        TextField("知识库名称", text: $name)
        TextField("筛选书名或笔记标题", text: $filter)
        Text("已选择 \(members.count) 项。仅加入本机可读书籍和无冲突的普通笔记。移除成员会使已选片段失效。")
            .font(.callout).foregroundStyle(.secondary)
        List {
            ForEach(items.filter { filter.isEmpty || $0.title.localizedStandardContains(filter) }) { item in
                membership(item.id, item.title)
            }
            ForEach(unavailable) { entry in
                membership(entry.member, "不可用的来源 · " + String(entry.id.uuidString.prefix(8)))
            }
        }
        HStack {
            Spacer()
            Button("取消") { editing = false; error = nil; selected = base?.id ?? bases.first?.id }
            Button("保存成员") {
                perform {
                    let saved = try await ReaderLibrary.shared.saveKnowledge(scope: scope, previous: base,
                                                                             name: name, members: members)
                    editing = false
                    await reload(preferred: saved.id)
                }
            }.buttonStyle(.borderedProminent).disabled(name.isEmpty)
        }
    }

    private func membership(_ member: ReaderKnowledgeBase.Member, _ title: String) -> some View {
        Toggle(title, isOn: Binding(get: { members.contains(member) }, set: { enabled in
            if enabled { members.insert(member) } else { members.remove(member) }
        }))
    }

    @ViewBuilder private var browser: some View {
        HStack {
            Picker("范围", selection: $selected) {
                if bases.isEmpty { Text("暂无知识库").tag(UUID?.none) }
                ForEach(bases) { base in
                    Text("\(base.name) · \(base.entries.count) 项").tag(Optional(base.id))
                }
            }.onChange(of: selected) { searchFilter = .init(); results = nil; error = nil }
            Button("新建") { edit(nil) }
            Button("管理成员") { edit(base) }.disabled(base == nil)
            Button("删除", role: .destructive) { deleting = true }.disabled(base == nil)
            Button("刷新", systemImage: "arrow.clockwise") {
                perform { await reload(preferred: selected) }
            }.labelStyle(.iconOnly)
        }
        if let base {
            ReaderKnowledgeFilters(scope: scope, base: base, filter: $searchFilter)
                .onChange(of: searchFilter) { results = nil }
        }
        HStack {
            TextField("搜索正文，支持单个汉字", text: $query)
                .onSubmit { search() }.onChange(of: query) { results = nil }
            Button("检索") { search() }.disabled(base == nil || query.isEmpty)
        }
        Text("每份资料最多显示 12 条。书籍只检索已有索引和 OCR 缓存，未命中不代表全文没有相关内容。")
            .font(.callout).foregroundStyle(.secondary)
        if let results {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    DisclosureGroup("检索覆盖 · \(results.coverage.count) 项资料 · \(results.hits.count) 个片段") {
                        Text(results.coverage.joined(separator: "\n")).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if results.hits.isEmpty { Text("未找到可引用的正文。请核对检索覆盖或打开书籍建立索引。") }
                    ForEach(results.hits) { hit in
                        Divider()
                        HStack {
                            Button {
                                perform {
                                    let account = ReaderCloudController.shared.libraryRevision
                                    let location = try await ReaderLibrary.shared.knowledgeLocation(scope: scope, hit: hit)
                                    guard account == ReaderCloudController.shared.libraryRevision else { return }
                                    jump = .init(location: location, scope: scope, account: account)
                                }
                            } label: {
                                Text(verbatim: hit.title).bold()
                                #if os(iOS)
                                    .foregroundStyle(.tint)
                                #endif
                            }
                            #if os(macOS)
                            .buttonStyle(.link)
                            #else
                            .buttonStyle(.plain)
                            #endif
                            Spacer()
                            let added = sources.contains { $0.text == hit.text }
                            Button(added ? "已加入" : "加入研究") {
                                let source = ResearchRun.Source(title: hit.title, text: hit.text, reference: hit.reference)
                                if let i = sources.firstIndex(where: { $0.title.isEmpty && $0.text.isEmpty }) {
                                    sources[i] = source
                                } else { sources.append(source) }
                            }.disabled(added || (sources.count >= 8 && !sources.contains { $0.title.isEmpty && $0.text.isEmpty }))
                        }
                        Text(verbatim: hit.text).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView(bases.isEmpty ? "新建知识库并选择资料" : "输入关键词查找原文",
                                   systemImage: "doc.text.magnifyingglass")
        }
    }

    private func edit(_ item: ReaderKnowledgeBase?) {
        selected = item?.id
        name = item?.name ?? ""
        members = Set(item?.entries.map(\.member) ?? [])
        filter = ""
        results = nil
        editing = true
    }

    private func search() {
        guard let base, !query.isEmpty else { return }
        results = nil
        perform { results = try await ReaderLibrary.shared.searchKnowledge(scope: scope, base: base, query: query, filter: searchFilter) }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func reload(preferred: UUID?) async {
        results = nil
        do {
            (bases, items) = try await ReaderLibrary.shared.knowledgeCatalog(scope: scope)
            selected = bases.first { $0.id == preferred }?.id ?? bases.first?.id
        } catch { self.error = error.localizedDescription }
    }
}
