#if os(macOS) || os(iOS)
import Foundation

@MainActor
enum ResearchRemote {
    struct Option: Identifiable {
        let service: OpenAIService
        let model: String
        let endpoint: URL
        var id: String { service.modelName(model) }
    }

    static func choices(in preferences: UserDefaults = .standard) throws -> [Option] {
        try OpenAIServices.load(in: preferences).filter(\.enabled).flatMap { service -> [Option] in
            let base = try OpenAIConfiguration.normalizedBaseURL(service.baseURL)
            guard base.scheme == "https" else { return [] }
            let endpoint = base.appendingPathComponent(OpenAIConfiguration.generationPath(useResponses: service.useResponses))
            return service.modelIDs.map { Option(service: service, model: $0, endpoint: endpoint) }
        }
    }

    static func check(_ run: ResearchRun, in preferences: UserDefaults = .standard) throws {
        guard let remote = run.remote, try choices(in: preferences).contains(where: {
            $0.service.id == remote.service && $0.endpoint == remote.endpoint && $0.model == run.model
        }) else { throw ResearchFailure("服务、端点或模型已变化，请重新创建任务。") }
        // Check original strings as well as JSON. Escaping quotes can hide a credential field.
        var fields = try [run.prompt(), run.goal, run.acceptance, run.model] + run.answers
        if run.phase == .research, run.sources.indices.contains(run.evidence.count) {
            let source = run.sources[run.evidence.count]
            fields += [source.title, source.text]
        } else {
            fields += run.evidence.map(\.quote) + run.sources.map(\.title) + run.claims.map(\.text)
        }
        guard !fields.contains(where: ResearchWeb.sensitive) else { throw ResearchFailure("发现疑似凭据，禁止远程发送。") }
    }

    static func step(_ run: ResearchRun) async throws -> ResearchRun.Action {
        guard let remote = run.remote, let attempt = run.attempt,
              run.reservations?[attempt.id.uuidString] == (try run.estimate()) else {
            throw ResearchFailure("缺少本轮授权或用量预留。")
        }
        let configuration: OpenAIConfiguration
        do {
            try check(run)
            configuration = try OpenAIConfiguration.load(serviceID: remote.service, expectedGenerationEndpoint: remote.endpoint)
        } catch { return .notSent(attempt.id) }
        try Task.checkCancellation()
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForResource = max(1, min(300, run.remainingTime))
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let result = try await OpenAIChatService(session: session).generate(modelID: run.model, messages: [
            .init(role: "system", content: ResearchRun.instruction),
            .init(role: "user", content: try run.prompt())
        ], configuration: configuration, temperature: 0, outputLimit: ResearchRun.outputLimit) { _, _ in }
        guard (1...63000).contains(result.promptTokens), (1...ResearchRun.outputLimit).contains(result.completionTokens) else {
            throw ResearchFailure("未获得有效用量，预留保留。")
        }
        let used = result.promptTokens + result.completionTokens
        do { try check(run) } catch { return .discard(attempt.id, used) }
        return .finish(attempt.id, result.text, used, result.finishReason != "stop")
    }
}
#endif
