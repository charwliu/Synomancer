import SwiftUI
import UniformTypeIdentifiers

struct ReaderKnowledgeExportView: View {
    let account: UUID
    let scope: UUID
    let base: ReaderKnowledgeBase
    private let library = ReaderLibrary.shared
    private let cloud = ReaderCloudController.shared
    @Environment(\.dismiss) private var dismiss
    @State private var preview: ReaderKnowledgeExport?
    @State private var choosing = false
    @State private var work: Task<Void, Never>?
    @State private var issue: String?
    @State private var published: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("导出知识库目录", systemImage: "square.and.arrow.up").font(.headline)
                Spacer()
                if work != nil {
                    ProgressView().controlSize(.small)
                    Button("取消") { work?.cancel() }
                } else {
                    Button("完成") { dismiss() }
                }
            }
            Text(verbatim: "\(base.name) · 修订 \(base.revision)").font(.title3)
            Text("导出整个知识库，不受检索筛选限制。书籍只记录出处和版本。Markdown、网页正文和可用附件将以明文保存，请确认目标目录的共享权限。")
                .font(.callout).foregroundStyle(.secondary)
            if let issue { Text(verbatim: issue).foregroundStyle(.orange).textSelection(.enabled) }
            if let preview {
                Text("\(preview.entries.count) 个成员 · \(preview.fileCount) 个文件及 manifest.json · \(preview.omissionCount) 个缺项")
                List(preview.entries) { entry in
                    row(entry)
                }
            } else {
                Spacer()
            }
            if let published {
                Text("已导出到新目录").font(.headline)
                Text(verbatim: published.path).textSelection(.enabled)
            } else if work == nil {
                HStack {
                    Button("刷新预览") { load() }
                    Spacer()
                    Button("确认并选择目标文件夹…") { choosing = true }
                        .buttonStyle(.borderedProminent).disabled(preview == nil)
                }
            } else {
                Text(preview == nil ? "正在核对成员与附件…" : "正在复核权限并写入目录…")
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 540, idealWidth: 660, minHeight: 480, idealHeight: 590)
        #endif
        .interactiveDismissDisabled(work != nil)
        .onAppear { if preview == nil && issue == nil { load() } }
        .onDisappear { work?.cancel() }
        .onChange(of: cloud.libraryRevision) { work?.cancel(); dismiss() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                guard let preview else { return }
                run {
                    let output = try await library.publishKnowledge(scope: scope, base: base, preview: preview, parent: folder)
                    guard account == cloud.libraryRevision else { return }
                    published = output
                }
            } catch let error as CocoaError where error.code == .userCancelled {}
            catch { issue = error.localizedDescription }
        }
    }

    private func row(_ entry: ReaderKnowledgeExport.Entry) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "\(entry.kind) · \(entry.title ?? String(entry.id.uuidString.prefix(8)))").bold()
            if let revision = entry.revision {
                Text(verbatim: "修订 \(revision)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let address = entry.address { Text(verbatim: address).font(.caption).textSelection(.enabled) }
            if entry.generation != nil { Text("仅清单，不含原书或索引正文").font(.caption) }
            ForEach(entry.files, id: \.path) { file in
                Text(verbatim: "\(file.path) · \(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))")
                    .font(.caption).textSelection(.enabled)
            }
            ForEach(entry.omissions.indices, id: \.self) { index in
                Text(verbatim: entry.omissions[index]).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private func load() {
        run {
            preview = nil
            let current = try await library.knowledgeExportPreview(scope: scope, base: base)
            guard account == cloud.libraryRevision, !Task.isCancelled else { return }
            preview = current
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil, account == cloud.libraryRevision else { return }
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError {}
            catch {
                preview = nil
                issue = error.localizedDescription
            }
        }
    }
}
