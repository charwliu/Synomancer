#if os(macOS)
import Foundation

/// Workers belong to the execution, not the sheet that initiated it.
actor BookTranslationWorker {
    static let shared = BookTranslationWorker()
    private var work: [UUID: Task<Void, Never>] = [:]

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
            defer { work[execution] = nil }
            var current = running
            do {
                while current.phase == .running {
                    try await source.validate()
                    let block = try await store.next(current)
                    let answer = try await BookTranslationModel.translate(block, config: current.config, cache: cache)
                    try await source.validate()
                    if current.completed + 1 == current.total {
                        let final = try await TranslationSource.open(current.config.book, generation: current.config.generation, scope: scope)
                        guard final.document.key == current.config.revision else { throw ReaderFailure.externalBookChanged }
                    }
                    current = try await store.commit(current, blockID: block.id, output: answer.text, truncated: answer.truncated)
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
