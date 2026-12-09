import Foundation

enum ChatGenerationService {
    @MainActor static func generate(modelID: String, provider: ModelProvider, messages: [LocalChatMessage],
                                   preferences: UserDefaults = .standard, openAIServiceID: String? = nil,
                                   expectedGenerationEndpoint: URL? = nil,
                                   readOpenAIKey: (String) throws -> String = { try ChatSecrets.read($0) }, temperature: Float? = nil,
                                   maxLocalTokens: Int = 2048, reuseLocalPromptCache: Bool = true,
                                   onProgress: @escaping @Sendable (String, Double?) -> Void = { _, _ in },
                  onUpdate: @escaping @Sendable (String, Int) -> Void) async throws -> LocalChatResult {
        switch provider {
        case .mlx:
            let cache = try await SpeechCacheAccess.authorizedConfiguration(in: preferences)
            return try await LocalChatService.shared.generate(modelID: modelID, messages: messages, cache: cache,
                temperature: temperature ?? Float(preferences.object(forKey: LocalQwenMTP.temperatureKey) as? Double ?? 0.6),
                maxTokens: maxLocalTokens,
                useMTP: preferences.object(forKey: LocalQwenMTP.enabledKey) as? Bool ?? true, frameReasoning: true,
                reusePromptCache: reuseLocalPromptCache, onProgress: onProgress, onUpdate: onUpdate)
        case .gemini:
            let configuration = try GeminiConfiguration.load(in: preferences)
            if let expectedGenerationEndpoint, configuration.generationEndpoint != expectedGenerationEndpoint {
                throw OpenAIError.message(String(localized: "The model endpoint changed. Reopen the preview to use the new address."))
            }
            return try await OpenAIChatService.shared.generate(modelID: modelID, messages: messages,
                configuration: configuration, temperature: temperature ?? 0.6, onUpdate: onUpdate)
        case .openai:
            let configuration = try OpenAIConfiguration.load(serviceID: openAIServiceID, in: preferences,
                                                              expectedGenerationEndpoint: expectedGenerationEndpoint, readKey: readOpenAIKey)
            return try await OpenAIChatService.shared.generate(modelID: modelID, messages: messages,
                configuration: configuration, temperature: temperature ?? 0.6, onUpdate: onUpdate)
        case .ollama:
            throw OpenAIError.message("This saved model is no longer supported. Select a local MLX, OpenAI or Gemini model.")
        }
    }
}
