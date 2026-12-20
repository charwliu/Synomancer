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
    
    private let swiftDataService: SwiftDataService
    private let preferences: UserDefaults
    private var discoveryID = UUID()
    var models: [LanguageModelSD] = []
    var supportsImages = false
    var selectedModel: LanguageModelSD?
    
    init(swiftDataService: SwiftDataService, preferences: UserDefaults = .standard) {
        self.swiftDataService = swiftDataService
        self.preferences = preferences
    }
    
    func setModel(model: LanguageModelSD?) {
        if let model, let available = models.first(where: { $0.name == model.name && $0.provider == model.provider }) {
            selectedModel = available
        } else {
            let preferred = preferences.string(forKey: "defaultMLXModel")
            selectedModel = models.first(where: { $0.name == preferred }) ?? models.first
        }
        supportsImages = selectedModel?.imageSupport ?? false
    }

    func setModel(modelName: String) {
        setModel(model: models.first(where: { $0.name == modelName }))
    }

    func loadModels() async throws {
        let request = UUID()
        discoveryID = request
        do {
            let openAIServices = try remoteConfiguration()
            let hasRemoteModels = openAIServices.contains { !$0.modelIDs.isEmpty }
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
            let stored = Dictionary(try swiftDataService.fetchModels().lazy.map { ($0.name, $0) },
                                    uniquingKeysWith: { first, _ in first })
            var available: [LanguageModelSD] = []
            for local in localModels {
                let model = stored[local.id]
                    ?? LanguageModelSD(name: local.id, imageSupport: local.supportsImages, modelProvider: .kernstride)
                model.provider = .kernstride
                model.imageSupport = local.supportsImages
                model.isAvailable = true
                available.append(model)
            }
            available += remoteModels(openAIServices: openAIServices, reusing: stored)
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
            clearModels()
            throw error
        }
    }

    /// Returns the reader's remote choices without scanning the local cache or changing the chat model store.
    func configuredRemoteModels() throws -> [LanguageModelSD] {
        let services = try remoteConfiguration()
        let remoteServices = services.filter { service in
            guard let host = URL(string: service.baseURL)?.host else { return false }
            return !OpenAIConfiguration.isLoopbackHost(host)
        }
        return remoteModels(openAIServices: remoteServices, reusing: [:])
    }

    private func remoteConfiguration() throws -> [OpenAIService] {
        try OpenAIServices.load(in: preferences).filter(\.enabled)
    }

    private func remoteModels(openAIServices: [OpenAIService],
                              reusing stored: [String: LanguageModelSD]) -> [LanguageModelSD] {
        openAIServices.flatMap { service in
            service.modelIDs.map { id in
                let name = service.modelName(id)
                let model = stored[name]
                    ?? LanguageModelSD(name: name, imageSupport: false, modelProvider: .openai)
                model.provider = .openai
                model.remoteServiceName = service.name
                model.imageSupport = false
                model.isAvailable = true
                return model
            }
        }
    }

    private func clearModels() {
        models = []
        selectedModel = nil
        supportsImages = false
        AppStore.shared.isReachable = false
    }

    func deleteAllModels() async throws {
        try swiftDataService.deleteModels()
        discoveryID = UUID()
        clearModels()
    }
}
