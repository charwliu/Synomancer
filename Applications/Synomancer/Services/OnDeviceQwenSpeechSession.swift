#if os(iOS) && !targetEnvironment(simulator)
import Foundation
import KernStrideTTS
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

    private var resident: (owner: UUID, model: SpeechModel)?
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

        let model: SpeechModel
        if let resident, resident.owner == owner {
            model = resident.model
        } else {
            if let resident { release(resident.owner) }
            model = try SpeechModel(configuration)
            try Task.checkCancellation()
            resident = (owner, model)
        }

        let voice = speaker == "auto" ? (language == "chinese" ? "vivian" : "ryan") : speaker
        try await model.speak(text: text, language: language, speaker: voice, consume: consume)
    }

    func release(_ owner: UUID) {
        if active == owner {
            releaseAfterSynthesis = true
            resident?.model.cancel()
        } else if resident?.owner == owner {
            resident = nil
        }
    }
}

private enum OnDeviceSpeechError: LocalizedError {
    case missingModel, insufficientMemory

    var errorDescription: String? {
        switch self {
        case .missingModel:
            String(localized: "Select a Qwen3-TTS 1.7B CustomVoice folder matching the chosen precision in Read Aloud settings.")
        case .insufficientMemory:
            String(localized: "Not enough memory for Qwen3-TTS. Close other apps or use Native.")
        }
    }
}

// OnDeviceQwenSpeech serializes calls. Only ks_tts_cancel may race with synthesis.
// The producer retains the handle and its security scope until Metal has stopped.
private final class SpeechModel: @unchecked Sendable {
    private let handle: OpaquePointer
    private let scopedRoot: URL?
    private static let worker = DispatchQueue(label: "com.synomancer.speech.kernstride", qos: .userInitiated)

    init(_ configuration: SpeechCacheAccess.Configuration) throws {
        let root = try configuration.resolve()
        let scoped = root.startAccessingSecurityScopedResource()
        do {
            let precision = UserDefaults.standard.integer(forKey: "kernStrideSpeechPrecision") == 16
                ? KS_TTS_BF16 : KS_TTS_INT8
            guard let folder = LocalTTSService.snapshot(root, prequantized: precision == KS_TTS_INT8) else {
                throw OnDeviceSpeechError.missingModel
            }
            guard os_proc_available_memory() > 3_000_000_000 else { throw OnDeviceSpeechError.insufficientMemory }
            var error = [CChar](repeating: 0, count: 1024)
            guard let model = ks_tts_open(folder.path, precision, &error, error.count) else {
                throw KernStrideError(String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
            handle = model
            scopedRoot = scoped ? root : nil
        } catch {
            if scoped { root.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    deinit {
        ks_tts_close(handle)
        scopedRoot?.stopAccessingSecurityScopedResource()
    }

    func cancel() { ks_tts_cancel(handle) }

    private final class Output: Sendable {
        let channel = AsyncThrowingStream<AudioChunk, Error>.makeStream()
        // Bound the producer even when playback pauses. Only the GCD worker waits.
        let slots = DispatchSemaphore(value: 2)
    }

    func speak(text: String, language: String, speaker: String,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try Task.checkCancellation()
        let output = Output()
        Self.worker.async { [self] in
            var error = [CChar](repeating: 0, count: 1024)
            let result = withExtendedLifetime(output) {
                ks_tts_speak(handle, text, language, speaker, { context, data, count in
                    guard let context, let data, count > 0 else { return 1 }
                    let output = Unmanaged<Output>.fromOpaque(context).takeUnretainedValue()
                    output.slots.wait()
                    let sink = output.channel.continuation
                    let samples = Array(UnsafeBufferPointer(start: data, count: count))
                    guard samples.allSatisfy(\.isFinite) else {
                        sink.finish(throwing: LocalTTSService.TTSError.invalidAudio)
                        return 1
                    }
                    if case .terminated = sink.yield(AudioChunk(samples: samples, sampleRate: 24000)) { return 1 }
                    return 0
                }, Unmanaged.passUnretained(output).toOpaque(), &error, error.count)
            }
            switch result {
            case 0: output.channel.continuation.finish()
            case 1: output.channel.continuation.finish(throwing: CancellationError())
            default:
                let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                output.channel.continuation.finish(throwing: KernStrideError(message))
            }
        }
        try await withTaskCancellationHandler {
            do {
                var received = false
                for try await chunk in output.channel.stream {
                    try Task.checkCancellation()
                    try await consume(chunk)
                    output.slots.signal()
                    received = true
                }
                try Task.checkCancellation()
                guard received else { throw LocalTTSService.TTSError.invalidAudio }
            } catch {
                cancel()
                output.channel.continuation.finish()
                output.slots.signal()
                await withCheckedContinuation { done in Self.worker.async { done.resume() } }
                throw error
            }
        } onCancel: {
            self.cancel()
            output.channel.continuation.finish(throwing: CancellationError())
            output.slots.signal()
        }
    }
}
#endif
