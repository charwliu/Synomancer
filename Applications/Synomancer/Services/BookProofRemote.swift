#if os(macOS) || os(iOS)
import Foundation

@MainActor
enum BookProofRemote {
    static func target(_ option: ResearchRemote.Option) -> BookProof.Target {
        .init(service: option.service.id, endpoint: option.endpoint, model: option.model, sendTemperature: option.service.sendTemperature)
    }

    static func check(_ selected: BookProof.Target, in preferences: UserDefaults = .standard) throws {
        guard try ResearchRemote.choices(in: preferences).contains(where: { target($0) == selected }) else {
            throw TranslationFailure("校对服务、模型或配置已变化，请重新打开校对页。")
        }
    }

    private struct Response: Decodable {
        struct Output: Decodable {
            struct Part: Decodable { let type: String; let text: String? }
            let type: String
            let role, status: String?
            let content: [Part]?
        }
        let id, object, model, status: String
        let metadata: [String: String]
        let usage: OpenAIChatService.Usage
        let output: [Output]

        var suggestion: String? {
            let messages = output.filter { $0.type != "reasoning" }
            guard status == "completed", messages.count == 1, let message = messages.first,
                  message.type == "message", message.role == "assistant", message.status == "completed",
                  let parts = message.content, parts.count == 1, parts.first?.type == "output_text"
            else { return nil }
            return parts.first?.text
        }
    }

    static func lookup(_ item: BookProof.Lookup, store: BookProofStore,
                       validate: @escaping @MainActor () async throws -> Void,
                       preferences: UserDefaults = .standard, settings: URLSessionConfiguration = .ephemeral,
                       readKey: (String) throws -> String = { try ChatSecrets.read($0) }) async throws {
        guard item.target.supportsLookup, try await store.snapshot().lookups.contains(item) else {
            throw TranslationFailure("该尝试已结算或不支持补查。")
        }
        try check(item.target, in: preferences)
        let configuration = try OpenAIConfiguration.load(serviceID: item.target.service, in: preferences,
                                                         expectedGenerationEndpoint: item.target.endpoint, readKey: readKey)
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 60
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let failure = TranslationFailure("未取得可核验的最终回执，保留原预留。")
        try Task.checkCancellation()
        guard let data = try? await OpenAIChatService(session: session).retrieve(item.response, configuration: configuration),
              let result = try? JSONDecoder().decode(Response.self, from: data),
              result.object == "response", result.id == item.response, result.model == item.model,
              result.metadata["attempt"] == item.id.uuidString,
              ["completed", "incomplete", "failed", "cancelled"].contains(result.status),
              (1...63000).contains(result.usage.input_tokens), (0...BookProof.limit).contains(result.usage.output_tokens),
              result.usage.total_tokens == result.usage.input_tokens + result.usage.output_tokens else { throw failure }
        var text = result.usage.output_tokens > 0 ? result.suggestion : nil
        do { try await validate(); try check(item.target, in: preferences); try Task.checkCancellation() }
        catch { text = nil }
        try await store.reconcile(item, text: text ?? "", tokens: result.usage.total_tokens, usable: text != nil)
    }

    static func send(_ approved: BookProof.Preview, retry: UUID?, store: BookProofStore,
                     validate: @escaping @MainActor () async throws -> Void,
                     preferences: UserDefaults = .standard, settings: URLSessionConfiguration = .ephemeral,
                     readKey: (String) throws -> String = { try ChatSecrets.read($0) }) async throws {
        try await validate()
        try check(approved.target, in: preferences)
        let configuration = try OpenAIConfiguration.load(serviceID: approved.target.service, in: preferences,
                                                         expectedGenerationEndpoint: approved.target.endpoint, readKey: readKey)
        try Task.checkCancellation()
        let ticket = try await store.claim(approved, retry: retry)
        let request = ticket.preview
        do {
            try await validate()
            guard try await store.maySend(ticket) else { throw CancellationError() }
            try check(request.target, in: preferences)
            try Task.checkCancellation()
        } catch {
            try await store.receive(ticket, .notSent)
            throw error
        }
        settings.httpCookieStorage = nil
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForResource = 300
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let storage: OpenAIChatService.Storage? = request.allowLookup ? .init(attempt: ticket.attempt) { id, model in
            guard id.utf8.count <= 200, id.wholeMatch(of: /resp_[A-Za-z0-9_-]+/) != nil,
                  !ResearchWeb.sensitive(id), ResearchRun.valid(model, 256), !ResearchWeb.sensitive(model) else {
                throw TranslationFailure("服务关联标识无效。")
            }
            try await store.record(ticket, response: id, model: model)
        } : nil
        let result: LocalChatResult
        do {
            result = try await OpenAIChatService(session: session).generate(modelID: request.target.model, messages: [
                .init(role: "system", content: BookProof.instruction),
                .init(role: "user", content: request.prompt)
            ], configuration: configuration, temperature: 0, outputLimit: BookProof.limit, storage: storage) { _, _ in }
        } catch {
            try await store.receive(ticket, .unknown)
            throw TranslationFailure("未能确认远程结果，预留保留。请先核实用量，系统不会自动重发。")
        }
        guard (1...63000).contains(result.promptTokens), (1...BookProof.limit).contains(result.completionTokens) else {
            try await store.receive(ticket, .unknown)
            throw TranslationFailure("没有有效的服务用量，已保留预留。")
        }
        var usable = result.finishReason == "stop"
        do { try await validate(); try check(request.target, in: preferences) } catch { usable = false }
        let reference = result.providerRequestID.flatMap { value in
            value.utf8.count <= 200 && !ResearchWeb.sensitive(value) &&
            value.range(of: #"^[A-Za-z0-9_.:-]+$"#, options: .regularExpression) != nil ? value : nil
        }
        try await store.receive(ticket, .result(text: result.text, tokens: result.promptTokens + result.completionTokens,
                                                provider: reference, usable: usable))
    }
}
#endif
