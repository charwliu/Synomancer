#if os(macOS)
import Foundation

/// Workers belong to the execution, not the sheet that initiated it.
actor BookTranslationWorker {
    static let shared = BookTranslationWorker()
    private var work: [UUID: Task<Void, Never>] = [:]

    private var live = [UUID: (first: Int, last: Int, tokens: Int)]()

    func status(_ execution: UUID) -> String? {
        guard let item = live[execution] else { return nil }
        return "正在翻译第 \(item.first + 1)–\(item.last + 1) 段 · 本次输出 \(item.tokens) token"
    }

    private func update(_ execution: UUID, first: Int, tokens: Int) {
        if live[execution]?.first == first { live[execution]?.tokens = tokens }
    }

    func resume(_ job: BookTranslation, scope: UUID, store: BookTranslationStore) async throws {
        let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
        guard source.document.key == job.config.revision else { throw ReaderFailure.externalBookChanged }
        var revision: BookTranslation.RevisionPlan?
        if let fork = job.config.fork {
            let rows = try await source.blocks()
            guard try TranslationTransfer.hash(rows) == job.sourceHash else { throw ReaderFailure.externalBookChanged }
            let plan = try await store.plan(parent: fork.parent, count: fork.count, terms: job.config.glossary,
                                            blocks: rows, scope: scope)
            guard plan.fork == fork else { throw TranslationFailure("原译稿或修订已变化，请重新预览术语变更。") }
            revision = plan
        }
        let plan = revision
        let cache = SpeechCacheAccess.configuration()
        guard try await LocalChatService.shared.models(cache: cache).contains(where: { $0.id == job.config.model }) else {
            throw TranslationFailure("本机模型不可用。")
        }
        try await source.validate()
        let running = try await store.begin(job)
        guard let execution = running.execution else { return }
        work[execution] = Task {
            defer { work[execution] = nil; live[execution] = nil }
            var current = running
            do {
                let catalog = try await source.catalog()
                while current.phase == .running {
                    try await source.validate()
                    let rows = try await store.nextChapter(current, catalog: catalog)
                    let first = current.completed
                    live[execution] = (first, first + rows.count - 1, 0)
                    let outputs = try await BookTranslationModel.translateChapter(rows, config: current.config, cache: cache, plan: plan) { tokens in
                        Task { await self.update(execution, first: first, tokens: tokens) }
                    }
                    try await source.validate()
                    if current.completed + rows.count == current.total {
                        let final = try await TranslationSource.open(current.config.book, generation: current.config.generation, scope: scope)
                        guard final.document.key == current.config.revision else { throw ReaderFailure.externalBookChanged }
                    }
                    current = try await store.commitChapter(current, rows: rows, outputs: outputs, protected: plan?.protected ?? [])
                }
                if current.phase == .draft, let delivery = current.config.plan {
                    if delivery.proofService != nil {
                        try await store.milestone(current.id, .init(message: "等待校对预览和批准"))
                    } else if delivery.folder != nil {
                        try await deliver(current, scope: scope, store: store)
                    }
                }
            } catch {
                _ = try? await store.stop(current, reason: error.localizedDescription)
            }
        }
    }

    private var delivering = Set<UUID>()

    func deliver(_ job: BookTranslation, scope: UUID, store: BookTranslationStore, texOnly: Bool = false) async throws {
        guard job.phase == .draft, let plan = job.config.plan, let path = plan.folder,
              delivering.insert(job.id).inserted else { throw TranslationFailure("没有交付目录或任务正在交付。") }
        defer { delivering.remove(job.id) }
        var project: URL?
        do {
            guard let bookmark = try await store.access(job.id) else { throw TranslationFailure("请重新授权交付目录。") }
            let folder = try ReaderMarkdownWorkspace.resolve(bookmark)
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            guard folder.standardizedFileURL.path == path else { throw TranslationFailure("交付目录已移动。") }
            let location = try await ReaderLibrary.shared.researchLocation()
            guard location.scope == scope else { throw ReaderFailure.cloudAccountChanged }
            let source = try await TranslationSource.open(job.config.book, generation: job.config.generation, scope: scope)
            let proof = try BookProofStore(url: location.url, job: job)
            func edition() async throws -> (blocks: [BookTranslation.Block], label: String, digest: String) {
                try await source.validate()
                let rows = try await proof.snapshot().rows
                guard !rows.values.contains(where: { $0.awaiting }) else { throw TranslationFailure("请等待在途校对完成。") }
                let blocks = try await store.draft(job)
                if rows.isEmpty {
                    let digest = try ResearchRun.digest(Data(ResearchRun.json(blocks).utf8))
                    return (blocks, "未校对稿", digest)
                }
                return try BookProof.edition(blocks, rows: rows)
            }
            let initial = try await store.draft(job)
            let rawDigest = try TranslationTransfer.draftDigest(initial.map(\.translation))
            let version = try await edition()
            let catalog = try await source.catalog()
            let report = try BookTranslationCoverage(job: job, blocks: version.blocks, catalog: catalog)
            let label = version.label == "未校对稿" ? version.label : (report.needsReview ? "修订稿 · 待核对" : version.label)
            let package = try await source.cloudPackage(job, blocks: version.blocks, edition: label, digest: version.digest)
            guard try await edition().digest == version.digest else { throw TranslationWorkspace.conflict }
            let directory = try package.publish(in: folder, id: UUID())
            project = directory
            let texFiles = package.files.filter { BookTeX.Input.allowed($0.key) || BookTeX.Input.asset($0.key) }
            let note = "\(label) · 缺项 \(report.missing)"
            guard plan.pdf && !texOnly else {
                try await store.milestone(job.id, .init(message: "已交付 TeX · " + note, manuscript: version.digest,
                    project: try? BookTeX.Input(files: texFiles).digest, path: directory.path))
                return
            }
            let input = try BookTeX.Input(files: texFiles)
            try await store.milestone(job.id, .init(message: "TeX 已保存 · PDF 待编译", manuscript: version.digest,
                project: input.digest, path: directory.path))
            guard let data = UserDefaults.standard.data(forKey: BookTeXClient.key), !data.isEmpty else {
                throw TranslationFailure("请在设置中启用 XeLaTeX。")
            }
            let compiler = try PropertyListDecoder().decode(BookTeX.Compiler.self, from: data)
            let client = try BookTeXClient()
            let request = BookTeX.Request(id: UUID(), compiler: compiler, input: input)
            let result = try await withTaskCancellationHandler {
                try await client.compile(request)
            } onCancel: { client.cancel(request.id) }
            guard try await edition().digest == version.digest else { throw TranslationWorkspace.conflict }
            let url = try BookTeXPublication.publish(result, job: request, directory: directory) {
                UserDefaults.standard.data(forKey: BookTeXClient.key) == data
            }
            let finalDraft = try await store.draft(job)
            guard try TranslationTransfer.draftDigest(finalDraft.map(\.translation)) == rawDigest,
                  let bytes = result.pdf, try Data(contentsOf: url) == bytes,
                  try await edition().digest == version.digest else { throw TranslationWorkspace.conflict }
            try await store.milestone(job.id, .init(message: "已生成 A4 PDF · " + note,
                manuscript: version.digest, project: input.digest, pdf: BookTeX.digest(bytes), draftDigest: rawDigest, path: url.path))
        } catch {
            let status = project == nil ? "待交付" : "工程已保留，待重新核验或编译"
            try? await store.milestone(job.id, .init(message: status + " · " + error.localizedDescription, path: project?.path))
            throw error
        }
    }

    func stop(_ job: BookTranslation, cancel: Bool, store: BookTranslationStore) async throws {
        _ = try await store.stop(job, cancel: cancel)
        if let execution = job.execution { work[execution]?.cancel() }
    }
}
extension BookTranslationStore {
    func plan(parent id: UUID, count: Int, terms: String, blocks: [BookTranslation.Block],
              scope: UUID) async throws -> BookTranslation.RevisionPlan {
        let location = try await ReaderLibrary.shared.researchLocation()
        guard location.scope == scope, let parent = try history().first(where: { $0.id == id }) else {
            throw ReaderFailure.cloudAccountChanged
        }
        var edits = [Int: String]()
        if parent.phase == .draft {
            let store = try BookProofStore(url: location.url, job: parent)
            edits = try await store.snapshot().rows.compactMapValues(\.edited)
        }
        return try revisionPlan(parent: id, count: count, terms: terms, blocks: blocks, edits: edits)
    }
}
#endif
