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

struct ReaderKnowledgeView: View {
    let account: UUID
    let open: (ReaderPARA.Destination) -> Void
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scope: UUID?
    @State private var bases = [ReaderKnowledgeBase]()
    @State private var items = [ReaderKnowledgeItem]()
    @State private var base: ReaderKnowledgeBase?
    @State private var editing = false
    @State private var name = ""
    @State private var members = Set<ReaderKnowledgeBase.Member>()
    @State private var deleting = false
    @State private var importing = false
    @State private var page: ReaderWebSnapshot?
    @State private var para: ReaderPARAView.Request?
    @State private var query = ""
    @State private var results: ReaderKnowledgeResults?
    @State private var issue: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                if editing || base != nil {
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
                } else {
                    Button("完成") { dismiss() }
                }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if editing {
                editor
            } else if let base {
                detail(base)
            } else {
                HStack {
                    Button("新建知识库") { edit() }.disabled(scope == nil)
                    Button("刷新") { run { try await reload() } }
                }
                List(bases) { value in
                    Button { select(value) } label: {
                        HStack {
                            Text(verbatim: value.name)
                            Spacer()
                            Text("\(value.entries.count) 个成员").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.overlay {
                    if bases.isEmpty && work == nil { Text("还没有知识库").foregroundStyle(.secondary) }
                }
            }
        }
        .padding()
        .disabled(work != nil)
        .interactiveDismissDisabled(editing || work != nil)
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 460, idealHeight: 600)
        #endif
        .task { if scope == nil { run { try await reload() } } }
        .onDisappear { work?.cancel() }
        .onChange(of: cloud.libraryRevision) { dismiss() }
        .onChange(of: query) { results = nil }
        .sheet(item: $page) { ReaderSnapshotView(page: $0) }
        .sheet(item: $para) { request in
            ReaderPARAView(request: request, account: account) { destination in
                guard account == cloud.libraryRevision else { return }
                if case .knowledge(let value) = destination { select(value) }
                else { dismiss(); open(destination) }
            }
        }
        .sheet(isPresented: $importing) {
            if let scope {
                ReaderSnapshotImport(scope: scope, account: account) { snapshot in
                    members.insert(.web(snapshot.id))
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

    private func detail(_ value: ReaderKnowledgeBase) -> some View {
        VStack {
            HStack {
                Button("编辑成员和名称") { edit() }
                Button("加入 PARA 分组") { para = .init(member: .knowledge(value.id), scope: scope) }
                Spacer()
                Button("删除", role: .destructive) { deleting = true }
            }
            HStack {
                TextField("在本库检索", text: $query)
                Button("检索") {
                    run {
                        guard let scope else { return }
                        results = nil
                        results = try await library.searchKnowledge(scope: scope, base: value, query: query)
                    }
                }.disabled(query.isEmpty)
                if results != nil { Button("查看成员") { query = ""; results = nil } }
            }
            List {
                if let results {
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
                                Button { show(item.id) } label: { Text(verbatim: item.title) }
                            } else { Text("来源不可用 · \(entry.id.uuidString.prefix(8))") }
                        }
                    }
                }
            }
        }
    }

    private func show(_ member: ReaderKnowledgeBase.Member, hit: ReaderKnowledgeHit? = nil) {
        run {
            guard let scope else { return }
            if let hit { try await library.validateKnowledge(scope: scope, selections: [(hit.reference, hit.text)]) }
            if case .web(let id) = member {
                page = try await library.webSnapshot(scope: scope, id: id)
            } else if let source = member.paraMember {
                let destination = try await library.paraDestination(scope: scope, member: source)
                guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                dismiss()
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
        base = value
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

struct ReaderSnapshotView: View {
    let page: ReaderWebSnapshot
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(verbatim: page.title).font(.headline)
                Spacer()
                Button("完成") { dismiss() }
            }
            ReaderSnapshotBody(page: page)
        }.padding()
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 420)
        #endif
    }
}

private struct ReaderSnapshotBody: View {
    let page: ReaderWebSnapshot
    var body: some View {
        Text(verbatim: page.url.absoluteString).textSelection(.enabled)
        Text("\(page.fetched ? "网络抓取" : "手动录入") · \(page.captured.formatted())").foregroundStyle(.secondary)
        ScrollView {
            Text(verbatim: page.text).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
    }
}

private struct ReaderSnapshotImport: View {
    let scope: UUID
    let account: UUID
    let saved: (ReaderWebSnapshot) -> Void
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
                Text("添加网页快照").font(.headline)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
                Button("取消") { dismiss() }
            }
            Text("确认后快照保存在本机，即使取消编辑知识库也会保留。").font(.callout)
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if let preview {
                Text(verbatim: preview.title).font(.headline)
                ReaderSnapshotBody(page: preview)
                HStack {
                    Button("返回") { self.preview = nil; issue = nil }
                    Spacer()
                    Button("确认保存快照") {
                        run {
                            try await ReaderLibrary.shared.registerWebSnapshot(scope: scope, page: preview)
                            guard account == ReaderCloudController.shared.libraryRevision, !Task.isCancelled else { return }
                            saved(preview)
                            dismiss()
                        }
                    }
                }
            } else {
                TextField("公开 HTTPS 网址", text: $address)
                TextField("标题", text: $title)
                #if os(macOS)
                Button("联网获取静态正文并预览") {
                    run {
                        let url = try ReaderWebSnapshot.publicURL(address.trimmingCharacters(in: .whitespacesAndNewlines))
                        let response = try await ResearchWeb.fetch(url, search: false)
                        try Task.checkCancellation()
                        preview = try ReaderWebSnapshot(address: url.absoluteString, title: title.isEmpty ? url.host() ?? "" : title,
                                                        text: response.text, captured: response.fetched, fetched: true)
                    }
                }
                #endif
                Text("手动粘贴静态正文").font(.callout)
                TextEditor(text: $text).border(.secondary)
                Button("预览粘贴内容") {
                    run { preview = try ReaderWebSnapshot(address: address, title: title, text: text) }
                }.disabled(text.isEmpty)
            }
        }
        .padding()
        .disabled(work != nil)
        .interactiveDismissDisabled(work != nil)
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
