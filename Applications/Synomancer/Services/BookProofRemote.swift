#if os(macOS)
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
        settings.timeoutIntervalForResource = 300
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        let result: LocalChatResult
        do {
            result = try await OpenAIChatService(session: session).generate(modelID: request.target.model, messages: [
                .init(role: "system", content: BookProof.instruction),
                .init(role: "user", content: request.prompt)
            ], configuration: configuration, temperature: 0, outputLimit: BookProof.limit) { _, _ in }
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
