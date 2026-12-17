import Foundation

enum ResearchModel {
    static func step(_ run: ResearchRun, cache: SpeechCacheAccess.Configuration) async throws -> ResearchRun.Action {
        guard let attempt = run.attempt else { throw ResearchFailure("尚未登记轮次") }
        let messages: [LocalChatMessage] = [
            .init(role: "system", content: ResearchRun.instruction),
            .init(role: "user", content: try run.prompt())
        ]
        let result = try await withThrowingTaskGroup(of: LocalChatResult.self) { group in
            group.addTask {
                try await LocalChatService.shared.generate(modelID: run.model, messages: messages, cache: cache,
                    temperature: 0, maxTokens: ResearchRun.outputLimit, reusePromptCache: false, backgroundResearch: true) { _, _ in }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(min(300, run.remainingTime)))
                throw ResearchFailure("本轮等待或推理超过时限，已暂停。")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
        return .finish(attempt.id, result.text, result.promptTokens + result.completionTokens, result.finishReason != "stop")
    }
}
