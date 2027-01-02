import Foundation

enum LocalChatPreferences {
    static let enabledKey = "localChatMTPEnabled"
    static let temperatureKey = "localChatTemperature"
    static let defaultTemperature = 0.0
    static let defaultMTP = true

    static func temperature(in preferences: UserDefaults) -> Float {
        Float(preferences.object(forKey: temperatureKey) as? Double ?? defaultTemperature)
    }

    static func mtpEnabled(in preferences: UserDefaults) -> Bool {
        preferences.object(forKey: enabledKey) as? Bool ?? defaultMTP
    }
}

enum LocalMTP {
    static func fallback(enabled: Bool, temperature: Float, hasWeights: Bool) -> String? {
        if !enabled { return "已关闭" }
        if temperature != 0 { return "温度非零" }
        if !hasWeights { return "缺少草稿权重" }
        return nil
    }

    static func status(fallback: String?, proposed: Int, accepted: Int, final: Bool) -> String {
        if let fallback { return "MTP · " + fallback }
        if proposed == 0 { return final ? "MTP · 未产生草稿" : "MTP · 等待验证" }
        if !final { return accepted > 0 ? "MTP · 已生效" : "MTP · 验证中" }
        let state = accepted > 0 ? "已生效" : "未接受草稿"
        return "MTP · \(state) · 接受 \(accepted)/\(proposed)"
    }
}

struct LocalChatMessage: Sendable {
    let role: String
    let content: String
    var image: Data? = nil
}

struct LocalBookTurn: Sendable {
    let output: URL
    var previous: URL? = nil
    var prefixOutput: URL? = nil
    var resumePrefix: URL? = nil
    var legacyTurn: URL? = nil
    var tokenLimit: Int? = nil
}

struct LocalBookCompactionRequired: Error {
    let promptTokens: Int
}

struct LocalChatResult: Sendable {
    let text: String
    let tokensPerSecond: Double
    var promptTokens: Int = 0
    var completionTokens: Int = 0
    var finishReason: String = "stop"
    var proposedDraftTokens: Int? = nil
    var acceptedDraftTokens: Int? = nil
    var mtpFallbackReason: String? = nil
    var mtpStatus: String {
        LocalMTP.status(fallback: mtpFallbackReason, proposed: proposedDraftTokens ?? 0,
                        accepted: acceptedDraftTokens ?? 0, final: true)
    }
    var promptSeconds: Double = 0
    var generationSeconds: Double = 0
    var cachedPromptTokens: Int = 0
    var providerRequestID: String? = nil
}

actor LocalChatService {
    static let shared = LocalChatService()
    private var engine: KernStrideChat?
    private var generating = false
    private var waitingImageTasks = 0
    private var foregroundWaiters = 0
    private var imageGeneration = 0
    var researchGate: (Int, Bool) { (imageGeneration, waitingImageTasks > 0 || generating || foregroundWaiters > 0) }

    // Queue outside the metered model attempt. A new image request changes
    // the generation even if it finishes between two polls.
    func waitForResearchSlot(generation: Int) async throws -> Bool {
        while imageGeneration == generation && researchGate.1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        return generation == imageGeneration
    }

    func clearPromptCache() { engine = nil }

    /// Reserve the same gate used by chat until image work (including GPU
    /// cleanup) finishes. Waiting image work takes precedence over new chats.
    func withUnloadedChat<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        imageGeneration &+= 1
        waitingImageTasks += 1
        defer { waitingImageTasks -= 1 }
        while generating {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        generating = true
        defer { generating = false }
        engine = nil
        return try await operation()
    }

    func models(cache: SpeechCacheAccess.Configuration) async throws -> [LocalChatModel] {
        let root = try cache.resolve()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        _ = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return try LocalChatModelCache.scan(in: root)
    }

    func generate(modelID: String, messages: [LocalChatMessage], cache: SpeechCacheAccess.Configuration,
                  temperature: Float = Float(LocalChatPreferences.defaultTemperature), maxTokens: Int = 2048, topP: Float = 1, stop: [String] = [], useMTP: Bool = LocalChatPreferences.defaultMTP, frameReasoning: Bool = false, reusePromptCache: Bool = true,
                  backgroundResearch: Bool = false, contextCapacity: Int? = nil, bookTurn: LocalBookTurn? = nil,
                  onProgress: @escaping @Sendable (String, Double?) -> Void = { _, _ in },
                  onMTP: @escaping @Sendable (String) -> Void = { _ in },
                  onUpdate: @escaping @Sendable (String, Int) -> Void) async throws -> LocalChatResult {
        onProgress("等待模型就绪", nil)
        if !backgroundResearch { foregroundWaiters += 1 }
        do {
            defer { if !backgroundResearch { foregroundWaiters -= 1 } }
            while generating || waitingImageTasks > 0 || (backgroundResearch && foregroundWaiters > 0) {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try Task.checkCancellation()
        generating = true
        defer { generating = false }
        let root = try cache.resolve()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        guard let model = try LocalChatModelCache.scan(in: root).first(where: { $0.id == modelID }) else {
            throw ChatError.modelUnavailable(modelID)
        }
        guard model.weightBytes < ProcessInfo.processInfo.physicalMemory * 4 / 5 else {
            throw ChatError.modelTooLarge(modelID)
        }
        if messages.contains(where: { $0.image != nil }) && !model.supportsImages { throw ChatError.imagesUnsupported }
        onProgress("KernStride · 加载模型并预填充", nil)
        let current = try engine ?? KernStrideChat()
        engine = current
        return try current.generate(model: model, messages: messages, temperature: temperature, topP: topP,
            maxTokens: maxTokens, stop: stop, mtp: useMTP, reasoning: frameReasoning, reuse: reusePromptCache,
            contextCapacity: contextCapacity, bookTurn: bookTurn, onMTP: onMTP, update: onUpdate)
    }

    // Hold a possible stop-sequence suffix until it is disambiguated by the
    // next chunk, so an HTTP stream never leaks a stop marker's partial prefix.
    nonisolated static func visibleText(_ text: String, stop: [String]) -> String {
        if let end = stop.compactMap({ text.range(of: $0)?.lowerBound }).min() {
            return String(text[..<end])
        }
        var held = 0
        for sequence in stop where sequence.count > 1 {
            let limit = min(text.count, sequence.count - 1)
            guard limit > held else { continue }
            for length in stride(from: limit, through: held + 1, by: -1) {
                if text.hasSuffix(sequence.prefix(length)) { held = length; break }
            }
        }
        return held == 0 ? text : String(text.dropLast(held))
    }

    enum ChatError: LocalizedError {
        case modelUnavailable(String), modelTooLarge(String), contextFull(Int), imagesUnsupported, invalidImage
        var errorDescription: String? {
            switch self {
            case .modelUnavailable(let id): "KernStride model is unavailable: \(id). Select a complete supported model in HF_HOME."
            case .modelTooLarge(let id): "The weights for \(id) exceed the memory available for local inference. Select a smaller or quantized model."
            case .contextFull(let limit): String(localized: "The conversation fills the model’s \(limit.formatted())-token context window. Shorten the input or start a new conversation.")
            case .imagesUnsupported: "Select a local vision model to send images."
            case .invalidImage: "The attached image could not be decoded."
            }
        }
    }
}
