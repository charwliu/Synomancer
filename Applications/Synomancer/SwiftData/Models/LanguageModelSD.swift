//
//  LanguageModelSD.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//

import Foundation
import SwiftData

@Model
final class LanguageModelSD: Identifiable {
    @Attribute(.unique) var name: String
    var isAvailable: Bool = false
    var imageSupport: Bool = false
    // Persist a primitive string. Legacy Codable enum storage can trap during
    // both reads and saves; existing rows recover their provider from the name.
    var providerID: String? = nil
    var remoteServiceName: String? = nil

    var provider: ModelProvider {
        get {
            switch providerID {
            case "mlx", "kernstride": return .kernstride
            case "gemini": return .gemini
            case "openai": return .openai
            case "ollama": return .ollama
            default:
                if name.hasPrefix("gemini:") { return .gemini }
                if name.hasPrefix("openai:") || name.hasPrefix("openai-service:") { return .openai }
                return name.contains("/") ? .kernstride : .ollama
            }
        }
        set {
            switch newValue {
            case .kernstride: providerID = "kernstride"
            case .gemini: providerID = "gemini"
            case .openai: providerID = "openai"
            case .ollama: providerID = "ollama"
            }
        }
    }
    
    @Relationship(deleteRule: .cascade, inverse: \ConversationSD.model)
    var conversations: [ConversationSD]? = []
    
    
    init(name: String, imageSupport: Bool = false, modelProvider: ModelProvider) {
        self.name = name
        self.imageSupport = imageSupport
        self.provider = modelProvider
    }
    
    @Transient var isNotAvailable: Bool {
        isAvailable == false
    }
}

// MARK: - Helpers
extension LanguageModelSD {
    var openAIServiceID: String? {
        guard provider == .openai, name.hasPrefix("openai-service:") else { return nil }
        return name.dropFirst("openai-service:".count).split(separator: ":", maxSplits: 1).first.map(String.init)
    }

    var requestModelID: String {
        switch provider {
        case .gemini: return name.hasPrefix("gemini:") ? String(name.dropFirst(7)) : name
        case .openai:
            if name.hasPrefix("openai-service:"), let separator = name.dropFirst("openai-service:".count).firstIndex(of: ":") {
                return String(name[name.index(after: separator)...])
            }
            return name.hasPrefix("openai:") ? String(name.dropFirst(7)) : name
        default: return name
        }
    }

    var displayName: String {
        switch provider {
        case .gemini: return "Gemini · " + requestModelID
        case .openai: return (remoteServiceName ?? openAIServiceID.map { "OpenAI " + $0.prefix(8) } ?? "OpenAI") + " · " + requestModelID
        default: return name
        }
    }

    var prettyName: String {
        if provider != .ollama { return displayName }
        guard let modelName = name.components(separatedBy: ":").first else {
            return name
        }
        
        return modelName.capitalized
    }
    
    var prettyVersion: String {
        let components = name.components(separatedBy: ":")
        if components.count >= 2 {
            return components[1]
        }
        return ""
    }
    
    var supportsImages: Bool {
        if imageSupport {
            return true
        }
        
        /// older technique to detect image modality
        /// @deprecated
        let imageSupportedModels = ["llava"]
        for modelName in imageSupportedModels {
            if name.contains(modelName) {
                return true
            }
        }
        return false
    }
    
    static var sample: [LanguageModelSD] {
        [
            .init(name: "Synomancer/Qwen4-35B-A3B-oQ4e-mtp-bf16", imageSupport: false, modelProvider: .kernstride),
            .init(name: "Qwen/Qwen4-35B-A3B", modelProvider: .kernstride)
        ]
    }
}
