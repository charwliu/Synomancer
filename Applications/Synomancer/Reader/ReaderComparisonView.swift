import SwiftUI

struct ReaderComparisonView: View {
    let scope: UUID
    let account: UUID
    let saved: (UUID) -> Void
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ReaderComparison
    @State private var query = ""
    @State private var hits = [ReaderComparison.Row]()
    @State private var materials = [ReaderComparison.Material]()
    @State private var work: Task<Void, Never>?
    @State private var issue: String?
    @State private var preview = false
    @State private var discard = false

    init(scope: UUID, project: ReaderPARA.Group, account: UUID, saved: @escaping (UUID) -> Void) {
        self.scope = scope
        self.account = account
        self.saved = saved
        _draft = State(initialValue: ReaderComparison(project: project))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("主题对照").font(.title2.bold())
                Text(verbatim: draft.project.details.name).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
                Button(preview ? "继续编辑" : "预览") { preview.toggle() }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled) }
            if preview {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: String(decoding: draft.render().source, as: UTF8.self))
                        .font(.body.monospaced()).textSelection(.enabled).fixedSize()
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                editor
            }
            HStack {
                Button("取消", role: .cancel) { discard = true }
                Spacer()
                Button("保存笔记并加入项目") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(work != nil)
        .padding()
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 660, minHeight: 480, idealHeight: 640)
        #endif
        .interactiveDismissDisabled()
        .confirmationDialog("放弃未保存的对照内容？", isPresented: $discard, titleVisibility: .visible) {
            Button("放弃", role: .destructive) { dismiss() }
        }
        .onAppear {
            run { materials = try await library.comparisonMaterials(scope: scope, project: draft.project) }
        }
        .onDisappear { work?.cancel() }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
    }

    private var editor: some View {
        List {
            Section("问题") {
                TextField("输入需要比较的问题", text: $draft.question, axis: .vertical)
                Text("可以先保存待查问题。选择项目材料或知识库成员后，核验原文再记录结论。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("查找项目书籍、笔记与知识库网页") {
                TextField("查找正文段落", text: $query).onChange(of: query) { hits = [] }
                Button("检索前 30 个匹配段落") {
                    let text = query
                    run {
                        let result = try await library.comparisonMatches(scope: scope, project: draft.project, query: text)
                        if text == query { hits = result }
                    }
                }.disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                ForEach(hits) { hit in
                    Button {
                        draft.rows.append(hit)
                        hits.removeAll { $0.id == hit.id }
                    } label: {
                        Text(verbatim: hit.material.title + " · \(hit.unit) · " + (hit.evidence?.text ?? hit.hit?.text ?? "")).lineLimit(3)
                    }.disabled(draft.rows.count >= 64)
                }
            }
            ForEach($draft.rows) { row in
                Section { fields(row) } header: {
                    Text(verbatim: row.wrappedValue.material.title).font(.headline)
                }
            }
            Section {
                Menu("添加对照来源", systemImage: "plus") {
                    ForEach(materials.filter { $0.web == nil }) { material in
                        Button {
                            draft.rows.append(.init(material: material))
                        } label: {
                            Label(material.title, systemImage: material.base == nil ? "doc" : "books.vertical")
                        }
                    }
                }.disabled(materials.isEmpty || draft.rows.count >= 64)
                if materials.isEmpty { Text("当前没有可用材料，请先在项目中添加书籍、笔记或知识库。").font(.caption) }
            }
            Section("综合判断") {
                TextField("归纳共识、分歧和待补证据", text: $draft.judgment, axis: .vertical).lineLimit(3...10)
            }
        }
    }

    @ViewBuilder
    private func fields(_ row: Binding<ReaderComparison.Row>) -> some View {
        let item = row.wrappedValue
        if let hit = item.hit, item.material.web != nil {
            Text(verbatim: hit.reference.label).font(.caption)
            Text(verbatim: hit.text).textSelection(.enabled)
        } else {
        HStack {
            if case .book = item.material.member {
                location("页 / 章节", value: row.unit, row: row)
                location("电子书段落", value: row.paragraph, row: row)
            } else {
                location("笔记段落", value: row.unit, row: row)
            }
            Spacer()
            Button("核验原文") {
                run {
                    let evidence = try await library.comparisonEvidence(scope: scope, project: draft.project, row: item)
                    guard let index = draft.rows.firstIndex(where: { $0.id == item.id }) else { return }
                    draft.rows[index].evidence = evidence
                }
            }.buttonStyle(.borderless)
        }
        }
        if let source = item.evidence {
            Text("\(source.citation.target.label) · 修订 \(source.revision.prefix(12))").font(.caption)
            if source.partial { Text("仅核验了下方显示的片段。").font(.caption).foregroundStyle(.secondary) }
            ScrollView {
                Text(verbatim: source.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 88).font(.callout).foregroundStyle(.secondary)
        }
        Picker("状态", selection: row.status) {
            ForEach(ReaderComparison.Status.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag($0) }
        }
        LabeledContent("作者原词") { TextField("摘记原词", text: row.wording) }
        LabeledContent("共同术语") { TextField("用于对照的表述", text: row.term) }
        LabeledContent("回答") { TextField("对此问题的回答", text: row.answer, axis: .vertical) }
        LabeledContent("适用条件") { TextField("限定范围", text: row.conditions, axis: .vertical) }
        Button("移除此行", role: .destructive) { draft.rows.removeAll { $0.id == item.id } }.buttonStyle(.borderless)
    }

    private func location(_ name: String, value: Binding<Int>, row: Binding<ReaderComparison.Row>) -> some View {
        HStack {
            Text(verbatim: name)
            TextField(name, value: Binding(get: { value.wrappedValue }, set: { number in
                if value.wrappedValue != number {
                    value.wrappedValue = number
                    row.evidence.wrappedValue = nil
                    row.hit.wrappedValue = nil
                    row.indexed.wrappedValue = nil
                }
            }), format: .number.grouping(.never)).frame(width: 58).textFieldStyle(.roundedBorder)
        }
    }

    private func save() {
        let snapshot = draft
        run {
            let revision = try await library.saveComparison(scope: scope, draft: snapshot)
            guard account == cloud.libraryRevision else { return }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            cloud.requestSync()
            saved(revision.noteID)
            dismiss()
        }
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
