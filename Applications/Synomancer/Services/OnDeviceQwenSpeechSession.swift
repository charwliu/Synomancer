#if os(iOS) && !targetEnvironment(simulator)
import AudioCommon
import Foundation
import MLX
import Qwen3TTS
import os

actor OnDeviceQwenSpeechSession: SpeechSynthesisSession {
    private let id = UUID()
    private let configuration: SpeechCacheAccess.Configuration
    private var closed = false

    init(configuration: SpeechCacheAccess.Configuration) {
        self.configuration = configuration
    }

    func speak(text: String, language: String, speaker: String,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        guard !closed else { throw CancellationError() }
        try await OnDeviceQwenSpeech.shared.speak(owner: id, configuration: configuration,
                                                  text: text, language: language, speaker: speaker, consume: consume)
    }

    func close() async {
        guard !closed else { return }
        closed = true
        await OnDeviceQwenSpeech.shared.release(id)
    }
}

/// Owns the Metal model and serializes generation across stopping and restarting playback.
private actor OnDeviceQwenSpeech {
    static let shared = OnDeviceQwenSpeech()

    private var resident: (owner: UUID, model: Qwen3TTSModel)?
    private var active: UUID?
    private var releaseAfterSynthesis = false

    func speak(owner: UUID, configuration: SpeechCacheAccess.Configuration,
               text: String, language: String, speaker: String,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        while active != nil { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        active = owner
        defer {
            active = nil
            if releaseAfterSynthesis {
                releaseAfterSynthesis = false
                release(owner)
            }
        }

        let model: Qwen3TTSModel
        if let resident, resident.owner == owner {
            model = resident.model
        } else {
            if let resident { release(resident.owner) }
            model = try load(configuration)
            try Task.checkCancellation()
            resident = (owner, model)
        }

        let voice = speaker == "auto" ? (language == "chinese" ? "vivian" : "ryan") : speaker
        var frames = 0
        try await model.synthesizeStreaming(text: text, language: language, speaker: voice,
                                             streaming: .init(firstChunkFrames: 4, chunkFrames: 6),
                                             languageExplicit: true) { chunk in
            try Task.checkCancellation()
            guard chunk.sampleRate == 24000, chunk.samples.allSatisfy(\.isFinite) else {
                throw LocalTTSService.TTSError.invalidAudio
            }
            if !chunk.samples.isEmpty {
                frames += chunk.samples.count
                try await consume(.init(samples: chunk.samples, sampleRate: chunk.sampleRate))
            }
        }
        guard frames > 0 else { throw LocalTTSService.TTSError.invalidAudio }
    }

    func release(_ owner: UUID) {
        if active == owner {
            releaseAfterSynthesis = true
        } else if resident?.owner == owner {
            resident = nil
            Memory.clearCache()
        }
    }

    private func load(_ configuration: SpeechCacheAccess.Configuration) throws -> Qwen3TTSModel {
        let root = try configuration.resolve()
        let accessing = root.startAccessingSecurityScopedResource()
        defer { if accessing { root.stopAccessingSecurityScopedResource() } }
        guard let bundle = LocalTTSCache.resolve(in: root, allowCompact: true) else {
            throw OnDeviceSpeechError.missingModel
        }
        let weightFiles = try [bundle.model, bundle.tokenizer].flatMap {
            try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])
                .filter { $0.pathExtension == "safetensors" }
        }
        let weights = try weightFiles.reduce(0) { total, url in
            let values = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey])
            return total + (values.fileSize ?? 0)
        }
        // Checkpoint bytes exclude the Metal working set and model initialization.
        guard os_proc_available_memory() > weights + max(weights / 2, 1_000_000_000) else {
            throw OnDeviceSpeechError.insufficientMemory
        }
        return try Qwen3TTSModel.fromLocal(modelDirectory: bundle.model, tokenizerDirectory: bundle.tokenizer,
                                           runtimeTalkerBits: 8, runtimePredictorBits: 8)
    }
}

private enum OnDeviceSpeechError: LocalizedError {
    case missingModel, insufficientMemory

    var errorDescription: String? {
        switch self {
        case .missingModel:
            String(localized: "Choose a Qwen3-TTS CustomVoice model folder with its speech tokenizer in Read Aloud settings.")
        case .insufficientMemory:
            String(localized: "This Qwen3-TTS model needs more memory than is currently available. Choose 8-bit weights, a smaller CustomVoice model, or Native.")
        }
    }
}
#endif
