import SwiftUI

struct ReaderAssemblyView: View {
    let scope: UUID
    let account: UUID
    let saved: (UUID) -> Void
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ReaderAssembly
    @State private var notes = [ReaderPersonalNote]()
    @State private var sources = [ReaderPersonalNote]()
    @State private var query = ""
    @State private var selection: UUID?
    @State private var preview: ReaderAssembly.Preview?
    @State private var work: Task<Void, Never>?
    @State private var issue: String?
    @State private var discard = false
    @State private var historical = false

    init(scope: UUID, project: ReaderPARA.Group, account: UUID, saved: @escaping (UUID) -> Void) {
        self.scope = scope
        self.account = account
        self.saved = saved
        _draft = State(initialValue: ReaderAssembly(project: project))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("组装草稿").font(.title2.bold())
                Text(verbatim: draft.project.details.name).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                if work != nil { ProgressView().controlSize(.small) }
            }
            if let issue { Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled) }
            if let preview {
                Text((draft.target == nil ? "新建 · " : "追加 · ") + preview.revision.title)
                ScrollView {
                    Text(verbatim: preview.revision.markdown).font(.body.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                Text("已固定 \(preview.added.count) 处取材修订。请核对段落、顺序和出处。").font(.caption)
            } else {
                editor
            }
            HStack {
                Button("取消", role: .cancel) { discard = true }
                Spacer()
                if let preview {
                    Button("返回编辑") { self.preview = nil; issue = nil }
                    Button("确认保存") { save(preview) }.buttonStyle(.borderedProminent)
                } else {
                    Button("预览全文") {
                        run { preview = try await library.previewAssembly(scope: scope, draft: draft) }
                    }.buttonStyle(.borderedProminent).disabled(draft.parts.isEmpty)
                }
            }
        }
        .disabled(work != nil)
        .padding()
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 680, minHeight: 480, idealHeight: 660)
        #endif
        .interactiveDismissDisabled()
        .confirmationDialog("放弃未保存的大纲？", isPresented: $discard, titleVisibility: .visible) {
            Button("放弃", role: .destructive) { dismiss() }
        }
        .alert("取材笔记已有新版本", isPresented: $historical) {
            Button("保留预览中的原修订") { if let preview { save(preview, accept: true) } }
            Button("取消", role: .cancel) {}
        } message: { Text("如需最新版本，请返回编辑，刷新材料后重新选择段落。") }
        .onAppear { refresh() }
        .onDisappear { work?.cancel() }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
    }

    private func name(_ note: ReaderPersonalNote) -> String {
        "\(note.displayTitle) · \(note.id.uuidString.prefix(8))"
    }

    private var editor: some View {
        List {
            Section("保存到") {
                Picker("目标", selection: $draft.target) {
                    Text("新建草稿").tag(UUID?.none)
                    ForEach(notes) { note in Text(verbatim: "追加到 " + name(note)).tag(Optional(note.id)) }
                }
                if draft.target == nil { TextField("草稿标题", text: $draft.title) }
            }
            Section("大纲 · \(draft.parts.count) / 64") {
                ForEach($draft.parts) { part in
                    outline(part)
                }
            }
            Section("从项目笔记选取段落") {
                Toggle("同时列出归档材料", isOn: $draft.includeArchives)
                    .onChange(of: draft.includeArchives) { refresh() }
                Toggle("包含其他项目中可用的公开笔记", isOn: $draft.includeProjects)
                    .onChange(of: draft.includeProjects) { refresh() }
                TextField("检索标题或正文", text: $query)
                let matches = sources.filter {
                    query.isEmpty || $0.displayTitle.localizedStandardContains(query) || $0.current.markdown.localizedStandardContains(query)
                }
                Button("刷新材料") { refresh() }
                if matches.isEmpty {
                    Text("请先向项目添加普通笔记、卡片或主题对照。").foregroundStyle(.secondary)
                } else {
                    Picker("来源", selection: $selection) {
                        Text("请选择").tag(UUID?.none)
                        ForEach(matches) { note in Text(verbatim: name(note)).tag(Optional(note.id)) }
                    }
                    if let note = matches.first(where: { $0.id == selection }) {
                        ForEach(note.current.blocks.indices, id: \.self) { index in
                            Button {
                                draft.parts.append(.init(noteID: note.id, revision: note.current.id, block: index))
                            } label: {
                                Label("\(index + 1) · " + fragment(note, index), systemImage: "plus.circle")
                                    .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(.borderless).disabled(draft.parts.count >= 64)
                        }
                    }
                }
            }
        }
    }

    private func fragment(_ note: ReaderPersonalNote, _ index: Int) -> String {
        let block = note.current.blocks[index]
        return String(decoding: note.current.source[block.start..<block.end].prefix(400), as: UTF8.self)
    }

    @ViewBuilder
    private func outline(_ binding: Binding<ReaderAssembly.Part>) -> some View {
        let part = binding.wrappedValue
        if let i = draft.parts.firstIndex(where: { $0.id == part.id }) {
            VStack(alignment: .leading) {
                HStack {
                    TextField("小标题（可选）", text: binding.heading)
                    Button("上移") { draft.parts.swapAt(i, i - 1) }.disabled(i == 0)
                    Button("下移") { draft.parts.swapAt(i, i + 1) }.disabled(i + 1 >= draft.parts.count)
                    Button("移除", role: .destructive) { draft.parts.remove(at: i) }
                }.buttonStyle(.borderless)
                if let note = sources.first(where: { $0.current.id == part.revision }) {
                    Text(verbatim: "\(i + 1). \(name(note)) · 段落 \(part.block + 1) · \(fragment(note, part.block))")
                        .font(.caption).lineLimit(2)
                } else { Text("来源已更新或不可用，请移除此项并重新选取。").foregroundStyle(.orange) }
            }
        }
    }

    private func refresh() {
        run {
            notes = try await library.assemblyNotes(scope: scope, project: draft.project)
            sources = try await library.assemblyNotes(scope: scope, project: draft.project, includeArchives: draft.includeArchives, includeProjects: draft.includeProjects)
            selection = sources.first?.id
        }
    }

    private func save(_ preview: ReaderAssembly.Preview, accept: Bool = false) {
        run {
            let result = try await library.saveAssembly(scope: scope, preview: preview, acceptHistorical: accept)
            guard account == cloud.libraryRevision else { return }
            NotificationCenter.default.post(name: .readerLibraryChanged, object: nil)
            cloud.requestSync()
            saved(result.noteID)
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
            catch is ReaderAssembly.Changed { historical = true }
            catch { issue = error.localizedDescription }
        }
    }
}
