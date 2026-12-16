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
                    let outputs = try await BookTranslationModel.translateChapter(rows, config: current.config, cache: cache) { tokens in
                        Task { await self.update(execution, first: first, tokens: tokens) }
                    }
                    try await source.validate()
                    if current.completed + rows.count == current.total {
                        let final = try await TranslationSource.open(current.config.book, generation: current.config.generation, scope: scope)
                        guard final.document.key == current.config.revision else { throw ReaderFailure.externalBookChanged }
                    }
                    current = try await store.commitChapter(current, rows: rows, outputs: outputs)
                }
            } catch {
                _ = try? await store.stop(current, reason: error.localizedDescription)
            }
        }
    }

    func stop(_ job: BookTranslation, cancel: Bool, store: BookTranslationStore) async throws {
        _ = try await store.stop(job, cancel: cancel)
        if let execution = job.execution { work[execution]?.cancel() }
    }
}
#endif
