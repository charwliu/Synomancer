import Foundation

/// The exact service, model and endpoint shown to the reader before sending text.
@MainActor
struct ReaderAIExternalModel {
    private enum Service {
        case openAI(String)
        case gemini
    }

    let displayName: String
    let endpoint: URL
    private let modelID: String
    private let service: Service

    init?(model: LanguageModelSD, preferences: UserDefaults = .standard) throws {
        let baseURL: URL
        let useResponses: Bool
        let serviceName: String
        switch model.provider {
        case .openai:
            let id = model.openAIServiceID ?? OpenAIService.legacyID
            guard let settings = try OpenAIServices.load(in: preferences).first(where: { $0.id == id }),
                  settings.enabled else { return nil }
            baseURL = try OpenAIConfiguration.normalizedBaseURL(settings.baseURL)
            useResponses = settings.useResponses
            serviceName = settings.name
            service = .openAI(id)
        case .gemini:
            guard preferences.bool(forKey: "geminiEnabled") else { return nil }
            baseURL = GeminiConfiguration.baseURL
            useResponses = false
            serviceName = "Gemini"
            service = .gemini
        case .mlx, .ollama:
            return nil
        }
        endpoint = baseURL.appendingPathComponent(OpenAIConfiguration.generationPath(useResponses: useResponses))
        modelID = model.requestModelID
        displayName = serviceName + " · " + modelID
    }

    func generate(messages: [LocalChatMessage], temperature: Float = 0.6,
                  preferences: UserDefaults = .standard,
                  readOpenAIKey: (String) throws -> String = { try ChatSecrets.read($0) }) async throws -> LocalChatResult {
        try Task.checkCancellation()
        let configuration: OpenAIConfiguration
        switch service {
        case .openAI(let id):
            configuration = try OpenAIConfiguration.load(serviceID: id, in: preferences,
                                                          expectedGenerationEndpoint: endpoint, readKey: readOpenAIKey)
        case .gemini:
            configuration = try GeminiConfiguration.load(in: preferences)
        }
        guard configuration.generationEndpoint == endpoint else {
            throw OpenAIError.message(String(localized: "The model endpoint changed. Reopen the preview to use the new address."))
        }
        try Task.checkCancellation()
        return try await OpenAIChatService.shared.generate(modelID: modelID, messages: messages, configuration: configuration,
                                                           temperature: temperature, onUpdate: { _, _ in })
    }
}
