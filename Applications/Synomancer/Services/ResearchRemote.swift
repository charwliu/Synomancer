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

    static func checkConfiguration(_ run: ResearchRun, in preferences: UserDefaults = .standard) throws {
        guard let remote = run.remote, try choices(in: preferences).contains(where: {
            $0.service.id == remote.service && $0.endpoint == remote.endpoint && $0.model == run.model &&
            (remote.temperatureEnabled == nil || remote.temperatureEnabled == $0.service.sendTemperature) &&
            (remote.nativeAction != true || $0.service.useResponses) && (remote.storeResponses != true || remote.canLookup)
        }) else { throw ResearchFailure("服务、端点或模型已变化，请重新创建任务。") }
    }

    static func check(_ run: ResearchRun, in preferences: UserDefaults = .standard) throws {
        try checkConfiguration(run, in: preferences)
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

    static func lookup(_ item: ResearchStore.Lookup, store: ResearchStore,
                       preferences: UserDefaults = .standard, settings: URLSessionConfiguration = .ephemeral,
                       readKey: (String) throws -> String = { try ChatSecrets.read($0) }) async throws {
        let failure = ResearchFailure("未取得可验证的最终回执。保留预留，不会重发原请求。")
        guard try await store.lookups().contains(item),
              let service = try choices(in: preferences).first(where: {
                  $0.service.id == item.service && $0.endpoint.absoluteString == "https://api.openai.com/v1/responses"
              }) else { throw failure }
        let configuration = try OpenAIConfiguration.load(serviceID: item.service, in: preferences,
            expectedGenerationEndpoint: service.endpoint, readKey: readKey)
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 60
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        guard let bytes = try? await OpenAIChatService(session: session).retrieve(item.response, configuration: configuration),
              let value = try? JSONDecoder().decode(OpenAIChatService.StoredResponse.self, from: bytes),
              value.id == item.response, value.object == "response", value.model == item.model,
              value.metadata["attempt"] == item.id.uuidString, ["completed", "incomplete", "failed", "cancelled"].contains(value.status),
              (1...63000).contains(value.usage.input_tokens), (0...ResearchRun.outputLimit).contains(value.usage.output_tokens),
              value.usage.total_tokens == value.usage.input_tokens + value.usage.output_tokens else { throw failure }
        let output = item.nativeAction ? value.action : value.suggestion
        let valid = value.usage.output_tokens > 0 && (output?.utf8.count ?? 0) <= 65536
        let data = try JSONEncoder().encode(ResearchStore.Output(text: valid ? output ?? "" : "",
                                                                  truncated: !valid || output == nil))
        try await store.recovery.receive(.init(id: item.ticket, result: data, finalUsage: Int64(value.usage.total_tokens)))
    }

    static func step(_ run: ResearchRun, store: ResearchStore,
                     validate: @MainActor () async throws -> Void = {},
                     preferences: UserDefaults = .standard, settings: URLSessionConfiguration = .ephemeral,
                     readKey: (String) throws -> String = { try ChatSecrets.read($0) }) async throws -> ResearchRun.Action {
        guard let remote = run.remote, let attempt = run.attempt,
              run.reservations?[attempt.id.uuidString] == (try run.estimate()) else {
            throw ResearchFailure("缺少本轮授权或用量预留。")
        }
        let configuration: OpenAIConfiguration
        do {
            try check(run, in: preferences)
            configuration = try OpenAIConfiguration.load(serviceID: remote.service, in: preferences,
                expectedGenerationEndpoint: remote.endpoint, readKey: readKey)
        } catch { return .notSent(attempt.id) }
        let ticket = try await store.claim(run)
        do {
            try await validate()
            try check(run, in: preferences)
            try Task.checkCancellation()
        } catch { return .notSent(attempt.id) }
        let storage: OpenAIChatService.Storage? = remote.storeResponses == true ? .init(attempt: attempt.id) { id, model in
            guard !ResearchWeb.sensitive(id), !ResearchWeb.sensitive(model) else { throw AgentRunStore.Failure.attemptMismatch }
            try await store.remember(ticket, response: id, model: model)
        } : nil
        settings.urlCache = nil
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.timeoutIntervalForResource = max(1, min(300, run.remainingTime))
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let result = try await OpenAIChatService(session: session).generate(modelID: run.model, messages: [
            .init(role: "system", content: ResearchRun.instruction),
            .init(role: "user", content: try run.prompt())
        ], configuration: configuration, temperature: 0, outputLimit: ResearchRun.outputLimit,
           storage: storage, nativeAction: remote.nativeAction == true) { _, _ in }
        guard (1...63000).contains(result.promptTokens), (1...ResearchRun.outputLimit).contains(result.completionTokens) else {
            throw ResearchFailure("未获得有效用量，预留保留。")
        }
        let used = result.promptTokens + result.completionTokens
        do {
            try await validate()
            try check(run, in: preferences)
        } catch {
            let discarded = try JSONEncoder().encode(ResearchStore.Output(text: "", truncated: true))
            try await store.recovery.receive(.init(id: ticket, result: discarded, finalUsage: Int64(used)))
            return .discard(attempt.id, used)
        }
        let output = ResearchStore.Output(text: result.text.utf8.count <= 65536 ? result.text : "",
                                          truncated: result.finishReason != "stop")
        try await store.recovery.receive(.init(id: ticket, result: try JSONEncoder().encode(output), finalUsage: Int64(used)))
        return .finish(attempt.id, result.text, used, result.finishReason != "stop")
    }
}
#endif
