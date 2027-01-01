import SwiftUI
import UniformTypeIdentifiers

private struct ReaderProjectFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let content = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = content
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

extension EnvironmentValues {
    @Entry var openReaderPARA: ReaderAction<ReaderPARA.Member?>? = nil
}

private extension ReaderPARA.Member {
    var type: String {
        switch self {
        case .book: "书籍"
        case .note: "笔记"
        case .knowledge: "知识库"
        }
    }

    var symbol: String {
        switch self {
        case .book: "book"
        case .note: "note.text"
        case .knowledge: "books.vertical"
        }
    }
}

struct ReaderPARAView: View {
    struct Request: Identifiable {
        struct DraftKey: Hashable {
            let member: ReaderPARA.Member?
            let category: ReaderPARA.Category?
            let startsNew: Bool
            let groupID: UUID?
        }

        let id = UUID()
        let member: ReaderPARA.Member?
        var scope: UUID?
        var category: ReaderPARA.Category? = .project
        var startsNew = false
        var groupID: UUID?
        var draftKey: DraftKey {
            .init(member: member, category: member == nil ? category : nil, startsNew: startsNew, groupID: groupID)
        }
    }

    let request: Request
    let account: UUID
    var drafts: ReaderShelfDrafts?
    var inlineAssignment = false
    @State private var groupName = ""
    private var embedded: Bool { drafts != nil || inlineAssignment }
    var finishAssignment: (() -> Void)?
    var selectionChanged: ((UUID?) -> Void)?
    let open: (ReaderPARA.Destination) -> Void
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: ReaderPARA.Catalog?
    @State private var category: ReaderPARA.Category? = .project
    @State private var selected: UUID?
    @State private var draft: ReaderPARA.EditSession?
    @State private var type = ""
    @State private var query = ""
    @State private var archive: UUID?
    @State private var manifest: ReaderPARA.Manifest?
    @State private var exportFile: ReaderProjectFile?
    @State private var exporting = false
    @State private var issue: String?
    @State private var work: Task<Void, Never>?
    @State private var snapshot: ReaderWebSnapshot?
    @State private var jump: ReaderKnowledgeJump?
    @State private var asking = false
    @State private var citedHit: ReaderKnowledgeHit?
    @State private var knowledge: ReaderKnowledgeBase?
    @State private var searchFilter = ReaderKnowledgeFilter()
    @State private var results: ReaderKnowledgeResults?
    @State private var assembling = false
    @State private var comparing: ReaderPARA.Group?
    @State private var comparisonNote: UUID?

    private var groups: [ReaderPARA.Group] { catalog?.groups ?? [] }
    private var group: ReaderPARA.Group? { groups.first { $0.id == selected } }
    private var usesSidebarCategory: Bool { embedded && request.member == nil }
    private var browserCategory: ReaderPARA.Category? { usesSidebarCategory ? request.category : category }
    private var filtered: [ReaderPARA.Group] {
        let category = browserCategory
        return groups.filter { category == nil ? $0.details.archived : !$0.details.archived && $0.details.category == category }
    }

    var body: some View {
        Group {
            if inlineAssignment, let member = request.member {
                assignment(member)
            } else if usesSidebarCategory {
                ReaderWorkspaceColumns(showsDetail: draft != nil || group != nil || manifest != nil || knowledge != nil) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(browserCategory?.label ?? "归档").font(.headline)
                            Spacer()
                            if work != nil { ProgressView().controlSize(.small) }
                            Button("刷新", systemImage: "arrow.clockwise") { run { try await load() } }
                                .labelStyle(.iconOnly)
                        }
                        .padding(.horizontal, 12)
                        if group == nil, draft == nil, let issue {
                            Text(verbatim: issue).font(.callout).foregroundStyle(.orange).padding(.horizontal, 12)
                        }
                        if let catalog { browser(catalog) }
                    }
                    .padding(.top, 12)
                    .disabled(draft != nil || manifest != nil || knowledge != nil)
                } detail: { split in
                    if group != nil || draft != nil || manifest != nil || knowledge != nil {
                        groupPane(split: split)
                    } else {
                        ContentUnavailableView("选择分组", systemImage: "square.grid.2x2")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            } else {
                groupPane(split: false)
            }
        }
        .disabled(work != nil)
        .interactiveDismissDisabled(!embedded && (work != nil || draft != nil))
        #if os(macOS)
        .frame(minWidth: embedded ? nil : 540, idealWidth: embedded ? nil : 640,
               minHeight: embedded ? nil : 480, idealHeight: embedded ? nil : 600)
        #endif
        .sheet(item: $jump) { $0 }
        .sheet(isPresented: $asking, onDismiss: {
            if let hit = citedHit {
                citedHit = nil
                run {
                    guard let scope = catalog?.scope else { return }
                    let location = try await library.knowledgeLocation(scope: scope, hit: hit)
                    guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                    jump = .init(location: location, scope: scope, account: account)
                }
            }
        }) {
            if let scope = catalog?.scope, let knowledge, let results {
                ReaderKnowledgeQuestionView(account: account, scope: scope, base: knowledge, query: query,
                    filter: searchFilter, results: results) { citedHit = $0 }
            }
        }
        .sheet(item: $snapshot) { ReaderSnapshotView(page: $0, scope: catalog?.scope) }
        .sheet(item: $comparing, onDismiss: {
            if let comparisonNote, account == cloud.libraryRevision {
                if !embedded { dismiss() }
                open(.note(comparisonNote))
            }
        }) { project in
            if let scope = catalog?.scope {
                if assembling {
                    ReaderAssemblyView(scope: scope, project: project, account: account) { comparisonNote = $0 }
                } else {
                    ReaderComparisonView(scope: scope, project: project, account: account) { comparisonNote = $0 }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: exportFile, contentType: .json,
                      defaultFilename: "Project-\(manifest?.project.id.uuidString ?? "PARA")") { result in
            exportFile = nil
            guard account == cloud.libraryRevision else { return }
            if case .failure(let error) = result { issue = error.localizedDescription }
        }
        .onAppear {
            category = request.category
            selected = request.groupID
            if let saved = drafts?.groups.removeValue(forKey: request.draftKey) {
                draft = saved
                category = saved.group.details.category
                selected = saved.expectedVersion == nil ? nil : saved.group.id
            } else if request.startsNew {
                let details = ReaderPARA.Details(id: UUID(), category: request.category ?? .resource,
                                                 name: "", archived: request.category == nil)
                draft = ReaderPARA.EditSession(.init(details: details), expectedVersion: nil)
            }
            run { try await load() }
        }
        .onChange(of: selected) { _, id in
            if usesSidebarCategory { selectionChanged?(id) }
        }
        .onDisappear {
            if let draft, account == cloud.libraryRevision {
                var target = request
                if usesSidebarCategory {
                    target.startsNew = draft.expectedVersion == nil
                    target.groupID = target.startsNew ? nil : draft.group.id
                }
                drafts?.groups[target.draftKey] = draft
            }
            work?.cancel()
        }
        .onChange(of: cloud.libraryRevision) {
            work?.cancel()
            exporting = false
            exportFile = nil
            manifest = nil
            if !embedded { dismiss() }
        }
    }

    private func groupPane(split: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if draft != nil || knowledge != nil || manifest != nil || (!split && selected != nil) {
                    Button("返回", systemImage: "chevron.left") { back() }
                } else if request.member != nil, let finishAssignment {
                    Button("返回", systemImage: "chevron.left", action: finishAssignment)
                }
                Text(manifest != nil ? "核对项目清单" : knowledge?.name ?? draft.map { _ in "编辑分组" } ?? group?.details.name ?? "PARA 分组")
                    .font(.title2.bold()).lineLimit(1)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
                if let manifest, let group {
                    Button("导出 JSON…") { export(manifest, group: group) }.buttonStyle(.borderedProminent)
                } else if draft != nil {
                    Button("保存") {
                        if let draft { save(draft.group, expected: draft.expectedVersion) }
                    }.buttonStyle(.borderedProminent)
                } else if !split {
                    Button("刷新", systemImage: "arrow.clockwise") { run { try await load() } }
                        .labelStyle(.iconOnly)
                    if !embedded { Button("完成") { dismiss() } }
                }
            }
            if let issue { Text(verbatim: issue).font(.callout).foregroundStyle(.orange) }
            if let manifest {
                manifestPreview(manifest)
            } else if let knowledge {
                knowledgePanel(knowledge)
            } else if let draft {
                @Bindable var session = draft
                editor($session.group, session: draft)
                    .id(ObjectIdentifier(draft))
            } else if let group {
                detail(group)
            } else if let catalog {
                browser(catalog)
            } else {
                Spacer()
            }
        }
        .padding()
    }

    private func assignment(_ member: ReaderPARA.Member) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("分组类型", selection: $category) {
                ForEach(ReaderPARA.Category.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                Text("归档").tag(ReaderPARA.Category?.none)
            }.pickerStyle(.segmented).labelsHidden()
            if let catalog {
                if filtered.isEmpty { Text("暂无分组").foregroundStyle(.secondary) }
                ForEach(filtered) { item in
                    let joined = item.members.contains(member)
                    Button {
                        toggle(member, in: item)
                    } label: {
                        Label(item.details.name, systemImage: joined ? "checkmark.circle.fill" : "circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .disabled(item.details.archived || (!joined && catalog.titles[member] == nil))
                    .accessibilityAddTraits(joined ? .isSelected : [])
                }
                if let category {
                    HStack {
                        TextField("新建\(category.label)", text: $groupName)
                            .textFieldStyle(.roundedBorder)
                        Button("创建并加入") {
                            let group = ReaderPARA.Group(details: .init(id: UUID(), category: category, name: groupName),
                                                         members: [member])
                            save(group, expected: nil)
                        }.disabled(groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                   catalog.titles[member] == nil)
                    }
                }
            }
            if work != nil { ProgressView().controlSize(.small) }
            if let issue {
                Text(verbatim: issue).foregroundStyle(.orange)
                Button("刷新") { run { try await load() } }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .readerOrganizationChanged).receive(on: RunLoop.main)) { _ in
            if work == nil { run { try await load() } }
        }
    }

    private func toggle(_ member: ReaderPARA.Member, in item: ReaderPARA.Group) {
        var next = item
        if item.members.contains(member) { next.members.removeAll { $0 == member } }
        else { next.members.append(member) }
        save(next, expected: item.details.version)
    }

    private func browser(_ catalog: ReaderPARA.Catalog) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let member = request.member {
                Label(catalog.titles[member] ?? "资料不可用", systemImage: member.symbol).lineLimit(2)
                Text("勾选分组即可加入，取消勾选只移除关联。").font(.caption).foregroundStyle(.secondary)
            }
            if !usesSidebarCategory {
                Picker("分组类型", selection: $category) {
                    ForEach(ReaderPARA.Category.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
                    Text("归档").tag(ReaderPARA.Category?.none)
                }.pickerStyle(.segmented).labelsHidden()
            }
            List(filtered) { item in
                HStack {
                    if let member = request.member, !item.details.archived {
                        let joined = item.members.contains(member)
                        Button(joined ? "移出分组" : "加入分组", systemImage: joined ? "checkmark.circle.fill" : "circle") {
                            toggle(member, in: item)
                        }.labelStyle(.iconOnly).buttonStyle(.borderless)
                            .disabled(!joined && catalog.titles[member] == nil)
                    }
                    Button {
                        selected = item.id
                        issue = nil
                        type = ""
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.details.name).font(.headline)
                                if !item.details.nextStep.isEmpty {
                                    Text("下一步  \(item.details.nextStep)").lineLimit(1).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text("\(item.members.count) 项").foregroundStyle(.secondary)
                            if !usesSidebarCategory { Image(systemName: "chevron.right") }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }.padding(.vertical, 4)
                .listRowBackground(selected == item.id ? Color.accentColor.opacity(0.16) : Color.clear)
                .accessibilityAddTraits(selected == item.id ? .isSelected : [])
            }.overlay {
                if filtered.isEmpty { ContentUnavailableView("暂无分组", systemImage: "square.grid.2x2") }
            }
            if let category = browserCategory, !usesSidebarCategory {
                Button("新建\(category.label)", systemImage: "plus") {
                    let members = request.member.flatMap { catalog.titles[$0] == nil ? nil : [$0] } ?? []
                    edit(.init(details: .init(id: UUID(), category: category, name: ""), members: members))
                }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var filter: some View {
        Picker("材料类型", selection: $type) {
            Text("全部").tag("")
            ForEach(["书籍", "笔记", "知识库"], id: \.self) { Text($0).tag($0) }
        }.pickerStyle(.segmented).labelsHidden()
    }

    private func detail(_ group: ReaderPARA.Group) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(group.details.category.label) · \(group.members.count) 项").foregroundStyle(.secondary)
                Spacer()
                if !group.details.archived {
                    if group.details.category == .project {
                        Menu("项目写作") {
                            Button("主题对照…") { assembling = false; comparing = group }
                            Button("组装草稿…") { assembling = true; comparing = group }
                        }
                    }
                    Button("编辑分组与材料") { edit(group) }
                }
                Button(group.details.archived ? "恢复分组" : "归档") {
                    var next = group
                    next.details.archived.toggle()
                    save(next, expected: group.details.version, transition: true)
                }
            }
            filter
            List {
                if group.details.category == .project {
                    Section("项目计划") {
                        LabeledContent("目标", value: group.details.goal)
                        LabeledContent("完成条件", value: group.details.completion)
                        LabeledContent("下一步", value: group.details.nextStep)
                        Button("导出项目清单…", systemImage: "square.and.arrow.up") {
                            run {
                                guard let scope = catalog?.scope else { return }
                                let preview = try await library.projectManifest(scope: scope, project: group)
                                guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                                manifest = preview
                            }
                        }.buttonStyle(.borderless)
                    }
                }
                Section("材料清单") {
                    ForEach(group.members.filter { type.isEmpty || $0.type == type }) { member in
                        HStack {
                            Button { resolve(member) } label: {
                                Label(catalog?.titles[member] ?? "\(member.type)已移除或不可访问", systemImage: member.symbol)
                            }.buttonStyle(.plain).disabled(catalog?.titles[member] == nil)
                            Spacer()
                            if !group.details.archived {
                                Menu("调整材料", systemImage: "ellipsis.circle") {
                                    Button("上移") { move(member, in: group, by: -1) }.disabled(member == group.members.first)
                                    Button("下移") { move(member, in: group, by: 1) }.disabled(member == group.members.last)
                                    Button("移出分组") { move(member, in: group, by: 0) }
                                }.labelStyle(.iconOnly).fixedSize()
                            }
                        }
                    }
                }
            }
            if group.details.archived {
                Text("在其他分组的编辑面板中选择此归档，即可复用材料。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func manifestPreview(_ preview: ReaderPARA.Manifest) -> some View {
        List {
            Section("项目计划") {
                Text(verbatim: preview.project.name).font(.headline)
                Text(preview.project.archived ? "已归档" : "在办")
                Text(verbatim: preview.project.id.uuidString).font(.caption).textSelection(.enabled)
                LabeledContent("目标", value: preview.project.goal)
                LabeledContent("完成条件", value: preview.project.completion)
                LabeledContent("下一步", value: preview.project.nextStep)
                LabeledContent("更新时间", value: preview.project.updated.formatted())
            }
            Section("全部材料 · \(preview.members.count) 项") {
                Text("清单包含项目说明、成员标题和稳定标识，不包含正文、附件或知识库内部成员。")
                    .font(.caption).foregroundStyle(.secondary)
                if preview.missing > 0 {
                    Text("\(preview.missing) 项缺失、受限或当前不可读，仅保留序号和可用状态。").foregroundStyle(.orange)
                }
                ForEach(preview.members, id: \.position) { entry in
                    VStack(alignment: .leading) {
                        Text(verbatim: "\(entry.position). \(entry.title ?? "不可用")")
                        if let key = entry.key {
                            Text(verbatim: key).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func export(_ preview: ReaderPARA.Manifest, group: ReaderPARA.Group) {
        run {
            guard let scope = catalog?.scope else { return }
            let data = try await library.exportProjectManifest(scope: scope, project: group, preview: preview)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            exportFile = ReaderProjectFile(data)
            exporting = true
        }
    }

    private func candidates(_ catalog: ReaderPARA.Catalog) -> [ReaderPARA.Member] {
        let source = groups.first { $0.id == archive }?.members ?? catalog.titles.keys.sorted {
            (catalog.titles[$0] ?? "").localizedStandardCompare(catalog.titles[$1] ?? "") == .orderedAscending
        }
        return source.filter {
            guard let title = catalog.titles[$0] else { return false }
            return (type.isEmpty || $0.type == type) && (query.isEmpty || title.localizedStandardContains(query))
        }
    }

    private func editor(_ value: Binding<ReaderPARA.Group>, session: ReaderPARA.EditSession) -> some View {
        let source = groups.first { $0.id == archive }
        return List {
            Section(value.wrappedValue.details.archived ? "归档" : value.wrappedValue.details.category.label) {
                LabeledContent("名称") { TextField("分组名称", text: value.details.name) }
                if value.wrappedValue.details.category == .project {
                    LabeledContent("目标") { TextField("可选", text: value.details.goal, axis: .vertical) }
                    LabeledContent("完成条件") { TextField("可选", text: value.details.completion, axis: .vertical) }
                    LabeledContent("下一步") { TextField("可选", text: value.details.nextStep, axis: .vertical) }
                }
            }
            Section("已选 \(value.wrappedValue.members.count) 项") {
                Picker("材料来源", selection: $archive) {
                    Text("全部可用材料").tag(UUID?.none)
                    ForEach(groups.filter { $0.details.archived }) { item in
                        Text("归档 · \(item.details.name)").tag(Optional(item.id))
                    }
                }
                filter
                TextField("搜索材料", text: $query)
                if let catalog {
                    ForEach(candidates(catalog)) { member in
                        Toggle(isOn: Binding(get: { value.wrappedValue.members.contains(member) }, set: { add in
                            session.select(member, included: add, from: source)
                        })) {
                            Label(catalog.titles[member] ?? "", systemImage: member.symbol)
                        }
                    }
                }
            }
        }
    }

    private func knowledgePanel(_ base: ReaderKnowledgeBase) -> some View {
        VStack(alignment: .leading) {
            if let scope = catalog?.scope {
                ReaderKnowledgeFilters(scope: scope, base: base, filter: $searchFilter)
            }
            HStack {
                TextField("在知识库中检索", text: $query)
                Button("检索") {
                    run {
                        guard let scope = catalog?.scope else { return }
                        let term = query, filter = searchFilter
                        let found = try await library.searchKnowledge(scope: scope, base: base, query: term, filter: filter)
                        try await library.rememberKnowledgeSearch(scope: scope, base: base, query: term, filter: filter)
                        guard !Task.isCancelled, account == cloud.libraryRevision, term == query, filter == searchFilter else { return }
                        results = found
                    }
                }.disabled(query.isEmpty)
                if results?.hits.isEmpty == false {
                    Button("选片段提问…") { asking = true }
                }
                #if os(macOS)
                if embedded || request.scope != nil {
                    Button("在知识库中查看") {
                        if !embedded { dismiss() }
                        open(.knowledge(base))
                    }
                }
                #endif
            }
            List {
                if let results {
                    ForEach(results.names) { item in
                        Text("名称匹配 · \(item.title)（非正文证据）")
                    }
                    ForEach(results.hits) { hit in
                        VStack(alignment: .leading) {
                            Button {
                                run {
                                    guard let scope = catalog?.scope else { return }
                                    let location = try await library.knowledgeLocation(scope: scope, hit: hit)
                                    guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                                    jump = .init(location: location, scope: scope, account: account)
                                }
                            } label: {
                                Text(verbatim: hit.title).font(.headline)
                            }
                            if case .web = hit.reference.entry.member {
                                Text(verbatim: hit.reference.label).font(.caption)
                            }
                            Text(verbatim: hit.text).textSelection(.enabled)
                        }
                    }
                    ForEach(results.coverage.indices, id: \.self) { Text(verbatim: results.coverage[$0]).foregroundStyle(.secondary) }
                    if results.hits.isEmpty { Text("未找到匹配材料") }
                } else {
                    Section("知识库成员") {
                        ForEach(base.entries) { entry in
                            if case .web(let id) = entry.member {
                                Button("网页快照 · \(id.uuidString.prefix(8))") {
                                    run {
                                        guard let scope = catalog?.scope else { return }
                                        snapshot = try await library.webSnapshot(scope: scope, id: id)
                                    }
                                }
                            } else if let member = entry.member.paraMember {
                                Button(catalog?.titles[member] ?? "资料不可用") { resolve(member) }
                                    .disabled(catalog?.titles[member] == nil)
                            }
                        }
                    }
                }
            }
        }.onChange(of: query) { results = nil }
        .onChange(of: searchFilter) { results = nil }
    }

    private func resolve(_ member: ReaderPARA.Member) {
        run {
            guard let scope = catalog?.scope else { return }
            let destination = try await library.paraDestination(scope: scope, member: member)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            if case .knowledge(let base) = destination {
                guard ReaderKnowledgeView.supported else { throw ReaderKnowledgeError("请在 Mac 或 iPad 上打开知识库。") }
                let prior = try await library.knowledgeSearch(scope: scope, base: base)
                guard account == cloud.libraryRevision, !Task.isCancelled else { return }
                knowledge = base
                searchFilter = prior?.filter ?? .init()
                query = prior?.query ?? ""
                results = nil
            } else {
                if !embedded { dismiss() }
                open(destination)
            }
        }
    }

    private func edit(_ value: ReaderPARA.Group) {
        type = ""
        query = ""
        archive = nil
        issue = nil
        draft = ReaderPARA.EditSession(value, expectedVersion: group?.details.version)
    }

    private func back() {
        issue = nil
        if manifest != nil { manifest = nil; exportFile = nil }
        else if draft != nil { draft = nil }
        else if knowledge != nil { knowledge = nil; results = nil }
        else { selected = nil }
    }

    private func move(_ member: ReaderPARA.Member, in group: ReaderPARA.Group, by delta: Int) {
        guard let index = group.members.firstIndex(of: member) else { return }
        var next = group
        if delta == 0 { next.members.remove(at: index) }
        else if next.members.indices.contains(index + delta) { next.members.swapAt(index, index + delta) }
        save(next, expected: group.details.version)
    }

    private func save(_ value: ReaderPARA.Group, expected: UUID?, transition: Bool = false) {
        let origins = draft?.origins ?? [:]
        run {
            guard let scope = catalog?.scope else { return }
            let saved = try await library.savePARA(scope: scope, group: value, expected: expected,
                                                   origins: origins)
            try await load()
            if inlineAssignment && expected == nil { groupName = "" }
            if transition { category = saved.details.archived ? nil : saved.details.category }
            if draft != nil { selected = saved.id; draft = nil; type = "" }
        }
    }

    private func load() async throws {
        let scope: UUID
        if let supplied = request.scope ?? catalog?.scope { scope = supplied }
        else { scope = try await library.researchLocation().scope }
        let loaded = try await library.paraCatalog(scope: scope)
        guard account == cloud.libraryRevision, !Task.isCancelled else { return }
        catalog = loaded
        if usesSidebarCategory, let selected, !filtered.contains(where: { $0.id == selected }) {
            self.selected = nil
        }
        if let group { category = group.details.archived ? nil : group.details.category }
        knowledge = nil
        results = nil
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
