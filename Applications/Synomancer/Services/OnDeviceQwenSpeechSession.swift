#if os(iOS) && !targetEnvironment(simulator)
import AVFoundation
import Foundation
import KernStrideTTS
import os

actor OnDeviceQwenSpeechSession: SpeechSynthesisSession {
    private let id = UUID()
    private let configuration: SpeechCacheAccess.Configuration
    private let reference: VoiceCloneReference?
    private var cloneAudio: CloneAudio?
    private var englishCloneAudio: CloneAudio?
    private var closed = false

    init(configuration: SpeechCacheAccess.Configuration, reference: VoiceCloneReference? = nil) {
        self.configuration = configuration
        self.reference = reference
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        guard !closed else { throw CancellationError() }
        let audio: CloneAudio?
        if let alternate = reference?.alternate(for: language) {
            if englishCloneAudio == nil { englishCloneAudio = try CloneAudio(alternate) }
            audio = englishCloneAudio
        } else {
            if cloneAudio == nil, let reference { cloneAudio = try CloneAudio(reference) }
            audio = cloneAudio
        }
        try await OnDeviceQwenSpeech.shared.speak(owner: id, configuration: configuration,
                                                  text: text, language: language, speaker: speaker, paragraph: paragraph,
                                                  cloneAudio: audio,
                                                  consume: consume)
    }

    func close() async {
        guard !closed else { return }
        closed = true
        await OnDeviceQwenSpeech.shared.stop(id)
    }
}

/// Owns the Metal model and serializes generation across stopping and restarting playback.
private actor OnDeviceQwenSpeech {
    static let shared = OnDeviceQwenSpeech()

    private var resident: (configuration: SpeechCacheAccess.Configuration, bf16: Bool, clone: Bool, model: SpeechModel)?
    private var contextOwner: UUID?
    private var active: (owner: UUID, output: SpeechModel.Output)?
    private var idleTask: Task<Void, Never>?
    private var expiry: ContinuousClock.Instant?
    private var discardAfterSynthesis = false
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])

    private init() {
        pressure.setEventHandler {
            Task { await OnDeviceQwenSpeech.shared.memoryWarning() }
        }
        pressure.activate()
    }

    private func memoryWarning() {
        if active != nil {
            discardAfterSynthesis = true
        } else {
            idleTask?.cancel()
            idleTask = nil
            expiry = nil
            resident = nil
        }
    }

    private func startIdleTimer() {
        guard resident != nil else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(600))
        expiry = deadline
        idleTask = Task {
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            guard expiry == deadline, active == nil else { return }
            resident = nil
            expiry = nil
            idleTask = nil
        }
    }

    func speak(owner: UUID, configuration: SpeechCacheAccess.Configuration,
               text: String, language: String, speaker: String, paragraph: UInt32?, cloneAudio: CloneAudio?,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        while active != nil { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        idleTask?.cancel()
        idleTask = nil
        // A suspended app may resume before the expiry task gets to run.
        if let expiry, expiry <= .now { resident = nil }
        expiry = nil
        let output = SpeechModel.Output()
        active = (owner, output)
        defer {
            active = nil
            if discardAfterSynthesis {
                resident = nil
                discardAfterSynthesis = false
            } else {
                startIdleTimer()
            }
        }

        let clone = cloneAudio != nil
        let bf16 = clone || UserDefaults.standard.integer(forKey: "kernStrideSpeechPrecision") == 16
        let model: SpeechModel
        if let resident, resident.configuration == configuration, resident.bf16 == bf16, resident.clone == clone {
            model = resident.model
        } else {
            resident = nil
            model = try SpeechModel(configuration, bf16: bf16, clone: clone)
            try Task.checkCancellation()
            resident = (configuration, bf16, clone, model)
        }

        let voice = speaker == "auto" ? (language == "chinese" ? "vivian" : "ryan") : speaker
        if contextOwner != owner { model.resetContext() }
        contextOwner = paragraph == nil ? nil : owner
        try await model.speak(text: text, language: language, speaker: voice, paragraph: paragraph,
                              cloneAudio: cloneAudio, output: output, consume: consume)
    }

    func stop(_ owner: UUID) {
        if let active, active.owner == owner {
            active.output.cancel()
            resident?.model.cancel()
        }
        if contextOwner == owner {
            contextOwner = nil
            resident?.model.resetContext()
        }
    }
}

private struct CloneAudio: Sendable {
    let samples: [Float]
    let transcript: String?

    init(_ reference: VoiceCloneReference) throws {
        let url = try reference.audioURL()
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize, (1...(128 << 20)).contains(size) else {
            throw LocalTTSService.TTSError.invalidReferenceAudio
        }
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        guard (1...30).contains(duration),
              let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw OnDeviceSpeechError.invalidReferenceDuration
        }
        var samples = [Float]()
        while samples.count <= 720_000 {
            try Task.checkCancellation()
            var failure: NSError?
            var readFailed = false
            let result = converter.convert(to: output, error: &failure) { count, status in
                if file.framePosition >= file.length {
                    status.pointee = .endOfStream
                    return nil
                }
                do { try file.read(into: input, frameCount: min(count, input.frameCapacity)) }
                catch { readFailed = true }
                if readFailed || input.frameLength == 0 {
                    status.pointee = .endOfStream
                    return nil
                }
                status.pointee = .haveData
                return input
            }
            guard !readFailed, failure == nil, result != .error, let pcm = output.floatChannelData,
                  result == .endOfStream || output.frameLength > 0 else {
                throw LocalTTSService.TTSError.invalidReferenceAudio
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: pcm[0], count: Int(output.frameLength)))
            if result == .endOfStream { break }
        }
        guard (24_000...720_000).contains(samples.count) else { throw OnDeviceSpeechError.invalidReferenceDuration }
        self.samples = samples
        self.transcript = reference.transcript
    }
}

private enum OnDeviceSpeechError: LocalizedError {
    case missingModel, missingCloneModel, invalidReferenceDuration, insufficientMemory

    var errorDescription: String? {
        switch self {
        case .missingModel:
            String(localized: "Select a Qwen3-TTS 1.7B CustomVoice folder matching the chosen precision in Read Aloud settings.")
        case .missingCloneModel:
            String(localized: "请选择包含 speech_tokenizer 的 Qwen3-TTS 1.7B Base BF16 模型文件夹。")
        case .invalidReferenceDuration:
            String(localized: "参考音频需要包含 1–30 秒的语音。")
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

    init(_ configuration: SpeechCacheAccess.Configuration, bf16: Bool, clone: Bool) throws {
        let root = try configuration.resolve()
        let scoped = root.startAccessingSecurityScopedResource()
        do {
            let precision = bf16 ? KS_TTS_BF16 : KS_TTS_INT8
            guard let folder = LocalTTSService.snapshot(root, prequantized: precision == KS_TTS_INT8, voiceClone: clone) else {
                throw clone ? OnDeviceSpeechError.missingCloneModel : OnDeviceSpeechError.missingModel
            }
            guard os_proc_available_memory() > 3_000_000_000 else { throw OnDeviceSpeechError.insufficientMemory }
            var error = [CChar](repeating: 0, count: 1024)
            let model = clone ? ks_tts_open_clone(folder.path, &error, error.count)
                              : ks_tts_open(folder.path, precision, &error, error.count)
            guard let model else {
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

    func resetContext() { Self.worker.async { [self] in ks_tts_reset_context(handle) } }

    final class Output: @unchecked Sendable {
        let channel = AsyncThrowingStream<AudioChunk, Error>.makeStream()
        // Only the GCD producer waits. Cancellation discards queued chunks, so
        // shutdown must not depend on the consumer acknowledging each one.
        private let condition = NSCondition()
        private var pending = 0
        private var cancelled = false
        // Only the serial synthesis callback updates the paragraph's frame offset.
        private var frames: UInt64 = 0

        func receive(_ data: UnsafePointer<Float>, count: Int, paragraph: UInt32? = nil,
                     startFrame: UInt64? = nil) -> Int32 {
            guard count > 0, reserve() else { return 1 }
            let sink = channel.continuation
            let samples = Array(UnsafeBufferPointer(start: data, count: count))
            guard samples.allSatisfy(\.isFinite), startFrame == nil || startFrame == frames else {
                sink.finish(throwing: LocalTTSService.TTSError.invalidAudio)
                return 1
            }
            frames += UInt64(count)
            if case .terminated = sink.yield(.init(samples: samples, sampleRate: 24000, paragraph: paragraph)) { return 1 }
            return 0
        }

        func reserve() -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while pending >= 2 && !cancelled { condition.wait() }
            guard !cancelled else { return false }
            pending += 1
            return true
        }

        func consumed() {
            condition.lock()
            pending -= 1
            condition.signal()
            condition.unlock()
        }

        func cancel() {
            condition.lock()
            cancelled = true
            condition.broadcast()
            condition.unlock()
            channel.continuation.finish(throwing: CancellationError())
        }
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?, cloneAudio: CloneAudio?,
               output: Output,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try Task.checkCancellation()
        Self.worker.async { [self] in
            var error = [CChar](repeating: 0, count: 1024)
            let result = withExtendedLifetime(output) {
                let context = Unmanaged.passUnretained(output).toOpaque()
                if let cloneAudio {
                    return cloneAudio.samples.withUnsafeBufferPointer { samples in
                        ks_tts_speak_clone(handle, text, language, samples.baseAddress, samples.count, cloneAudio.transcript ?? "",
                                           { context, data, count in
                                               guard let context, let data else { return 1 }
                                               return Unmanaged<Output>.fromOpaque(context).takeUnretainedValue()
                                                   .receive(data, count: count)
                                           }, context, &error, error.count)
                    }
                }
                if let paragraph {
                    return ks_tts_speak_paragraph(handle, text, language, speaker, paragraph, { context, id, start, data, count in
                        guard let context, let data else { return 1 }
                        return Unmanaged<Output>.fromOpaque(context).takeUnretainedValue()
                            .receive(data, count: count, paragraph: id, startFrame: start)
                    }, context, &error, error.count)
                }
                return ks_tts_speak(handle, text, language, speaker, { context, data, count in
                    guard let context, let data else { return 1 }
                    return Unmanaged<Output>.fromOpaque(context).takeUnretainedValue().receive(data, count: count)
                }, context, &error, error.count)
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
                    guard chunk.paragraph == paragraph else { throw LocalTTSService.TTSError.invalidAudio }
                    try await consume(chunk)
                    output.consumed()
                    received = true
                }
                try Task.checkCancellation()
                guard received else { throw LocalTTSService.TTSError.invalidAudio }
            } catch {
                cancel()
                output.cancel()
                await withCheckedContinuation { done in Self.worker.async { done.resume() } }
                throw error
            }
        } onCancel: {
            self.cancel()
            output.cancel()
        }
    }
}
#endif
