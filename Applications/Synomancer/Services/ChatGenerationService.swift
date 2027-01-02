import Foundation

enum LocalChatOutputLimit {
    static let key = "localChatOutputLimit"
    static let defaultValue = 8_192
    static let choices = [2_048, 4_096, defaultValue, 16_384, 32_768]

    static func load(in preferences: UserDefaults = .standard) -> Int {
        let saved = preferences.integer(forKey: key)
        return choices.contains(saved) ? saved : defaultValue
    }
}

enum ChatGenerationService {
    @MainActor static func generate(modelID: String, provider: ModelProvider, messages: [LocalChatMessage],
                                   preferences: UserDefaults = .standard, openAIServiceID: String? = nil,
                                   expectedGenerationEndpoint: URL? = nil,
                                   readOpenAIKey: (String) throws -> String = { try ChatSecrets.read($0) }, temperature: Float? = nil,
                                   maxLocalTokens: Int = 2048, reuseLocalPromptCache: Bool = true, frameReasoning: Bool = true,
                                   localContextCapacity: Int? = nil, bookTurn: LocalBookTurn? = nil,
                                   onProgress: @escaping @Sendable (String, Double?) -> Void = { _, _ in },
                                   onMTP: @escaping @Sendable (String) -> Void = { _ in },
                                   onUpdate: @escaping @Sendable (String, Int) -> Void) async throws -> LocalChatResult {
        switch provider {
        case .kernstride:
            let cache = try await SpeechCacheAccess.authorizedConfiguration(in: preferences)
            return try await LocalChatService.shared.generate(modelID: modelID, messages: messages, cache: cache,
                temperature: temperature ?? LocalChatPreferences.temperature(in: preferences),
                maxTokens: maxLocalTokens,
                useMTP: LocalChatPreferences.mtpEnabled(in: preferences), frameReasoning: frameReasoning,
                reusePromptCache: reuseLocalPromptCache, contextCapacity: localContextCapacity, bookTurn: bookTurn,
                onProgress: onProgress, onMTP: onMTP, onUpdate: onUpdate)
        case .openai:
            let configuration = try OpenAIConfiguration.load(serviceID: openAIServiceID, in: preferences,
                                                              expectedGenerationEndpoint: expectedGenerationEndpoint, readKey: readOpenAIKey)
            return try await OpenAIChatService.shared.generate(modelID: modelID, messages: messages,
                configuration: configuration, temperature: temperature ?? 0.6, onUpdate: onUpdate)
        case .gemini, .ollama:
            throw OpenAIError.message("This saved model is no longer supported. Select a KernStride or OpenAI model.")
        }
    }
}
