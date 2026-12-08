//
//  LanguageModelStore.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//



import Foundation
import SwiftData

@Observable @MainActor
final class LanguageModelStore {
    static let shared = LanguageModelStore(swiftDataService: SwiftDataService.shared)
    
    private var swiftDataService: SwiftDataService
    private let preferences: UserDefaults
    private var discoveryID = UUID()
    @MainActor var models: [LanguageModelSD] = []
    @MainActor var supportsImages = false
    @MainActor var selectedModel: LanguageModelSD?
    
    init(swiftDataService: SwiftDataService, preferences: UserDefaults = .standard) {
        self.swiftDataService = swiftDataService
        self.preferences = preferences
    }
    
    @MainActor
    func setModel(model: LanguageModelSD?) {
        if let model, let available = models.first(where: { $0.name == model.name && $0.provider == model.provider }) {
            selectedModel = available
        } else {
            let preferred = preferences.string(forKey: "defaultMLXModel")
            selectedModel = models.first(where: { $0.name == preferred }) ?? models.first
        }
        supportsImages = selectedModel?.imageSupport ?? false
    }

    @MainActor
    func setModel(modelName: String) {
        setModel(model: models.first(where: { $0.name == modelName }))
    }

    func loadModels() async throws {
        let request = UUID()
        discoveryID = request
        do {
            let (geminiIDs, openAIServices) = try remoteConfiguration()
            let hasRemoteModels = !geminiIDs.isEmpty || openAIServices.contains { !$0.modelIDs.isEmpty }
            var localModels: [LocalChatModel] = []
            do {
                let cache = !hasRemoteModels
                    ? try await SpeechCacheAccess.authorizedConfiguration(in: preferences)
                    : SpeechCacheAccess.configuration(in: preferences)
                localModels = try await LocalChatService.shared.models(cache: cache)
            } catch {
                // A remote model remains usable when a removable local cache is absent.
                if !hasRemoteModels { throw error }
            }
            try Task.checkCancellation()
            guard discoveryID == request else { return }
            let stored = try swiftDataService.fetchModels()
            var available: [LanguageModelSD] = []
            for local in localModels {
                let model = stored.first(where: { $0.name == local.id })
                    ?? LanguageModelSD(name: local.id, imageSupport: local.supportsImages, modelProvider: .mlx)
                model.provider = .mlx
                model.imageSupport = local.supportsImages
                model.isAvailable = true
                available.append(model)
            }
            available += remoteModels(geminiIDs: geminiIDs, openAIServices: openAIServices, reusing: stored)
            // Old provider rows remain attached to their saved conversations.
            // Never delete them during discovery: their relationship cascades.
            try swiftDataService.saveModels(models: available)
            models = available
            setModel(model: selectedModel)
            let preferred = preferences.string(forKey: "defaultMLXModel")
            if !available.contains(where: { $0.name == preferred }), let selectedModel {
                preferences.set(selectedModel.name, forKey: "defaultMLXModel")
            }
            AppStore.shared.isReachable = !available.isEmpty
        } catch {
            guard discoveryID == request else { return }
            models = []
            selectedModel = nil
            supportsImages = false
            AppStore.shared.isReachable = false
            throw error
        }
    }

    /// Returns the reader's remote choices without scanning the local cache or changing the chat model store.
    func configuredRemoteModels() throws -> [LanguageModelSD] {
        let (geminiIDs, services) = try remoteConfiguration()
        let remoteServices = services.filter { service in
            guard let host = URL(string: service.baseURL)?.host else { return false }
            return !OpenAIConfiguration.isLoopbackHost(host)
        }
        return remoteModels(geminiIDs: geminiIDs, openAIServices: remoteServices, reusing: [])
    }

    private func remoteConfiguration() throws -> ([String], [OpenAIService]) {
        (GeminiConfiguration.modelIDs(in: preferences), try OpenAIServices.load(in: preferences).filter(\.enabled))
    }

    private func remoteModels(geminiIDs: [String], openAIServices: [OpenAIService],
                              reusing stored: [LanguageModelSD]) -> [LanguageModelSD] {
        let gemini = geminiIDs.map { id in
            let name = "gemini:" + id
            let model = stored.first(where: { $0.name == name })
                ?? LanguageModelSD(name: name, imageSupport: false, modelProvider: .gemini)
            model.provider = .gemini
            model.imageSupport = false
            model.isAvailable = true
            return model
        }
        let openAI = openAIServices.flatMap { service in
            service.modelIDs.map { id in
                let name = service.modelName(id)
                let model = stored.first(where: { $0.name == name })
                    ?? LanguageModelSD(name: name, imageSupport: false, modelProvider: .openai)
                model.provider = .openai
                model.remoteServiceName = service.name
                model.imageSupport = false
                model.isAvailable = true
                return model
            }
        }
        return gemini + openAI
    }

    func deleteAllModels() async throws {
        await MainActor.run {
            self.models = []
            self.selectedModel = nil
            self.supportsImages = false
            AppStore.shared.isReachable = false
        }
        try swiftDataService.deleteModels()
    }
}
