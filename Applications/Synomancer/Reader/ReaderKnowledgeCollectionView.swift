import SwiftUI

struct ReaderKnowledgeCollectionView: View {
    let account: UUID
    let scope: UUID
    let base: ReaderKnowledgeBase
    let saved: (ReaderKnowledgeBase) -> Void
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var collections = [ReaderCollection]()
    @State private var preview: ReaderLibrary.KnowledgeCollectionPreview?
    @State private var issue: String?
    @State private var work: Task<Void, Never>?
    @State private var progress = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if preview != nil && work == nil {
                    Button("返回") { load() }
                }
                Text("从自建收藏加入").font(.headline)
                Spacer()
                if work != nil {
                    ProgressView().controlSize(.small)
                    Button("取消") { work?.cancel() }
                } else {
                    Button("关闭") { dismiss() }
                }
            }
            Text(verbatim: "目标知识库 · \(base.name)")
            Text("按收藏顺序追加可用书籍，保留已有成员。加入后独立维护，收藏后续增删不会改变知识库。")
                .font(.callout).foregroundStyle(.secondary)
            if let issue { Text(verbatim: issue).foregroundStyle(.orange) }
            if work != nil { Text(verbatim: progress).font(.callout) }
            if let preview {
                review(preview)
            } else {
                List(collections) { collection in
                    Button {
                        inspect(collection)
                    } label: {
                        HStack {
                            Image(systemName: "folder")
                            Text(verbatim: collection.name)
                            Spacer()
                            Text(verbatim: String(collection.id.prefix(8))).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .disabled(work != nil)
                .overlay {
                    if collections.isEmpty && work == nil && issue == nil {
                        Text("请先在书库新建收藏并添加书籍。").foregroundStyle(.secondary)
                    }
                }
                Button("刷新收藏") { load() }.disabled(work != nil)
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 510, idealWidth: 620, minHeight: 430, idealHeight: 540)
        #endif
        .interactiveDismissDisabled(work != nil)
        .onAppear { load() }
        .onDisappear { work?.cancel() }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
    }

    private func review(_ value: ReaderLibrary.KnowledgeCollectionPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: value.collection.name).font(.headline)
            Text("将加入 \(value.additions.count) 本 · 已有 \(value.existing) 本 · 跳过 \(value.skipped) 本")
            List(value.rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.title).font(.headline)
                    HStack {
                        Text(verbatim: row.status.rawValue)
                            .foregroundStyle(row.status == .add ? Color.accentColor : Color.secondary)
                        Spacer()
                        Text(verbatim: String(row.membership.bookID.prefix(10)))
                    }.font(.caption)
                }
            }.overlay {
                if value.rows.isEmpty { Text("此收藏没有书籍").foregroundStyle(.secondary) }
            }
            HStack {
                Button("重新预览") { inspect(value.collection) }
                Spacer()
                Button("确认加入 \(value.additions.count) 本") {
                    run("正在复核并加入书籍…") {
                        let updated = try await library.addKnowledgeCollection(scope: scope, preview: value)
                        guard account == cloud.libraryRevision else { return }
                        saved(updated)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(value.additions.isEmpty || issue != nil)
            }.disabled(work != nil)
        }
    }

    private func load() {
        run("正在读取收藏…") {
            preview = nil
            let values = try await library.knowledgeCollections(scope: scope)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            collections = values
        }
    }

    private func inspect(_ collection: ReaderCollection) {
        run("正在核验书籍、版本和复制权限…") {
            let value = try await library.previewKnowledgeCollection(scope: scope, collection: collection, base: base)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            preview = value
        }
    }

    private func run(_ label: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        issue = nil
        progress = label
        work = Task {
            defer { work = nil }
            do { try await operation() }
            catch is CancellationError {}
            catch { issue = error.localizedDescription }
        }
    }
}
