import SwiftUI
import UniformTypeIdentifiers

struct ResearchArchiveDetail: View {
    let archive: ResearchArchive
    var scope: UUID? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var excerpt: String?
    @State private var selection: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: archive.state.title).font(.title2.bold())
                Text(verbatim: archive.state.run_id.uuidString).font(.caption)
                Text(verbatim: archive.manifest.exported_at)
                Text("\(archive.state.status.rawValue) · 检查点 \(archive.state.checkpoint_seq) · \(archive.state.rounds) 轮 · \(archive.state.tokens) 个词元")
                if archive.verified {
                    Label("正式交付归档 · 文件与核验配对已验证", systemImage: "checkmark.seal")
                } else if let error = archive.pairingError {
                    Text("交付配对失败 · " + error).foregroundStyle(.orange)
                } else {
                    Text("部分归档 · " + (archive.state.omission ?? "未验证")).foregroundStyle(.orange)
                }
                Text("文件校验仅确认包内一致性。请自行确认归档来源。").font(.caption)
                ForEach(archive.manifest.files, id: \.name) { item in
                    Text(verbatim: "\(item.name) · \(item.size) 字节").font(.callout.monospaced())
                }
                if let brief = archive.brief {
                    Divider()
                    Text(archive.verified ? "简报与证据" : "简报与证据（未验证）").font(.headline)
                    Text(verbatim: brief)
                }
                if let verification = archive.verification {
                    Divider()
                    Text(archive.verified ? "逐条核验" : "包内记录（未验证）").font(.headline)
                    ForEach(verification.claims.indices, id: \.self) { i in
                        let claim = verification.claims[i]
                        let verdict = verification.verdicts.indices.contains(i) ? verification.verdicts[i] : "缺失"
                        Text(verbatim: "\(claim.text) \(claim.citations) · \(claim.kind.rawValue) → \(verdict)")
                    }
                }
                if let links = archive.state.locators {
                    Text("受限正文未导出。每次查看均在本设备核对权限和原修订。")
                    ForEach(links, id: \.number) { item in
                        Button("核对原文 [\(item.number)] · 偏移 \(item.offset)") {
                            guard let scope else { return }
                            let token = UUID()
                            selection = token
                            Task {
                                let text = try? await ReaderLibrary.shared.archivedQuote(scope: scope, reference: item.reference,
                                    offset: item.offset, length: item.length, digest: item.digest)
                                guard selection == token, scenePhase == .active else { return }
                                excerpt = text ?? "来源未授权、原修订缺失或摘要不匹配。"
                            }
                        }.disabled(scope == nil)
                    }
                }
                if let data = archive.files["evidence.jsonl"] {
                    DisclosureGroup("证据记录") { Text(verbatim: String(decoding: data, as: UTF8.self)) }
                }
                DisclosureGroup("运行轨迹") {
                    if let trace = archive.files["events.jsonl"] {
                        Text(verbatim: String(decoding: trace, as: UTF8.self)).font(.caption.monospaced())
                    } else { Text(verbatim: archive.state.events.joined(separator: "\n")) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding().textSelection(.enabled)
        }
        .onChange(of: scenePhase) { _, _ in excerpt = nil; selection = nil }
        .onChange(of: scope) { _, _ in excerpt = nil; selection = nil }
        .alert("原修订核对", isPresented: Binding(get: { excerpt != nil }, set: { if !$0 { excerpt = nil } })) {
            Button("关闭") { excerpt = nil }
        } message: {
            Text(verbatim: excerpt ?? "")
        }
    }
}

struct ResearchArchiveView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    @State private var archive: ResearchArchive?
    @State private var preview = false
    @State private var snapshots = [ResearchArchive]()
    @State private var scope: UUID?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        VStack {
            HStack {
                if archive != nil {
                    Button("返回") { archive = nil }
                    if preview {
                        Spacer()
                        Button("确认导入") { save() }.buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("导入运行归档", systemImage: "folder") { choosing = true }.disabled(scope == nil)
                }
                Spacer()
                if busy { ProgressView() }
                Button("关闭") { dismiss() }
            }.padding()
            if let error { Text(verbatim: error).foregroundStyle(.orange) }
            if let archive { ResearchArchiveDetail(archive: archive, scope: scope) }
            else {
                List(snapshots) { item in
                    HStack {
                        Button {
                            archive = item
                            preview = false
                        } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: item.state.title)
                                Text(verbatim: item.manifest.exported_at + " · " + (item.verified ? "已验证" : item.pairingError ?? "部分归档"))
                                    .font(.caption)
                            }
                        }.buttonStyle(.plain)
                        Spacer()
                        Button("移除本机副本", role: .destructive) {
                            perform {
                                try await store().remove(item.id)
                                try await refresh()
                            }
                        }.buttonStyle(.borderless)
                    }
                }.overlay {
                    if snapshots.isEmpty { ContentUnavailableView("尚未导入运行归档", systemImage: "archivebox") }
                }
            }
        }
        .disabled(busy)
#if os(macOS)
        .frame(width: 640, height: 540)
#endif
        .onAppear {
            perform {
                scope = try await ReaderLibrary.shared.researchLocation().scope
                try await refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderLibrary.partitionChanged).receive(on: RunLoop.main)) { _ in
            scope = nil
            archive = nil
            snapshots = []
            dismiss()
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            perform {
                let directory = try result.get()
                let loaded = try await Task.detached {
                    let access = directory.startAccessingSecurityScopedResource()
                    defer { if access { directory.stopAccessingSecurityScopedResource() } }
                    return try ResearchArchive.load(directory)
                }.value
                _ = try await store()
                preview = true
                archive = loaded
            }
        }
    }

    private func store() async throws -> ResearchArchiveStore {
        let location = try await ReaderLibrary.shared.researchLocation()
        guard location.scope == scope else { throw ReaderFailure.cloudAccountChanged }
        return try ResearchArchiveStore(url: location.url)
    }

    private func refresh() async throws {
        let history = try await store().history()
        guard scope != nil else { return }
        snapshots = history.snapshots
        if history.damaged > 0 { error = "已隔离 \(history.damaged) 份损坏的本机归档。" }
    }

    private func save() {
        guard let archive else { return }
        perform {
            try await store().save(archive)
            try await refresh()
            preview = false
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await operation() } catch { self.error = error.localizedDescription }
        }
    }
}
