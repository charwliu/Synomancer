#if (os(iOS) && !targetEnvironment(simulator)) || (os(macOS) && canImport(KernStrideTTS))
import AVFoundation
import Foundation
import KernStrideTTS
import os
#if os(macOS)
import Speech
#endif

actor OnDeviceQwenSpeechSession: SpeechSynthesisSession {
    private let id = UUID()
    private let configuration: SpeechCacheAccess.Configuration
    private let reference: VoiceCloneReference?
    private var cloneAudio: CloneAudio?
    private var englishCloneAudio: CloneAudio?
    private let closed = OSAllocatedUnfairLock(initialState: false)

    init(configuration: SpeechCacheAccess.Configuration, reference: VoiceCloneReference? = nil) {
        self.configuration = configuration
        self.reference = reference
    }

    static func designSample(configuration: SpeechCacheAccess.Configuration, text: String, language: String,
                             instruction: String) async throws -> [Float] {
        try await OnDeviceQwenSpeech.shared.designSample(configuration: configuration, text: text,
                                                          language: language, instruction: instruction)
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try await speak(text: text, language: language, speaker: speaker, paragraph: paragraph,
                        expandedStandaloneLetters: false, consume: consume)
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?, expandedStandaloneLetters: Bool,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        guard !closed.withLock({ $0 }) else { throw CancellationError() }
        var audio: CloneAudio?
        let alternate = reference?.alternate(for: language)
        if let alternate {
            if englishCloneAudio == nil { englishCloneAudio = try CloneAudio(alternate) }
            audio = englishCloneAudio
        } else {
            if cloneAudio == nil, let reference { cloneAudio = try CloneAudio(reference) }
            audio = cloneAudio
        }
        #if os(macOS)
        if let decoded = audio, decoded.transcript == nil, let selected = alternate ?? reference {
            audio = try await decoded.transcribing(selected, language: language)
        }
        #endif
        try await OnDeviceQwenSpeech.shared.speak(owner: id, configuration: configuration,
                                                  text: text, language: language, speaker: speaker, paragraph: paragraph,
                                                  cloneAudio: audio, expandedStandaloneLetters: expandedStandaloneLetters,
                                                  closed: closed,
                                                  consume: consume)
    }

    func close() async {
        let wasClosed = closed.withLock { value in
            let previous = value
            value = true
            return previous
        }
        guard !wasClosed else { return }
        await OnDeviceQwenSpeech.shared.stop(id)
    }
}

/// Owns the Metal model and serializes generation across stopping and restarting playback.
private actor OnDeviceQwenSpeech {
    static let shared = OnDeviceQwenSpeech()

    private var resident: (configuration: SpeechCacheAccess.Configuration, bf16: Bool, clone: Bool, model: SpeechModel)?
    private var contextOwner: UUID?
    private var active: (owner: UUID, output: SpeechModel.Output)?
    private var waiting = [CheckedContinuation<Void, Never>]()
    #if os(iOS)
    private var idleTask: Task<Void, Never>?
    private var expiry: ContinuousClock.Instant?
    #endif
    private var discardAfterSynthesis = false
    #if os(iOS)
    private var recheckCloneMemory = false
    #endif
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])

    private init() {
        let pressure = self.pressure
        pressure.setEventHandler { [weak pressure] in
            guard let pressure else { return }
            let critical = pressure.data.contains(.critical)
            Task { await OnDeviceQwenSpeech.shared.memoryWarning(critical: critical) }
        }
        pressure.activate()
    }

    private func memoryWarning(critical: Bool) {
        if active != nil {
            #if os(iOS)
            if !critical, resident?.clone == true {
                // The embedded worker releases scratch and the mutable suffix before it completes.
                recheckCloneMemory = true
            } else {
                discardAfterSynthesis = true
            }
            #else
            discardAfterSynthesis = true
            #endif
        } else {
            #if os(iOS)
            idleTask?.cancel()
            idleTask = nil
            expiry = nil
            #endif
            resident = nil
        }
    }

    #if os(iOS)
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

    #endif

    func speak(owner: UUID, configuration: SpeechCacheAccess.Configuration,
               text: String, language: String, speaker: String, paragraph: UInt32?, cloneAudio: CloneAudio?,
               expandedStandaloneLetters: Bool, closed: OSAllocatedUnfairLock<Bool>,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        while active != nil {
            try Task.checkCancellation()
            guard !closed.withLock({ $0 }) else { throw CancellationError() }
            await withCheckedContinuation { waiting.append($0) }
        }
        try Task.checkCancellation()
        guard !closed.withLock({ $0 }) else { throw CancellationError() }
        #if os(iOS)
        idleTask?.cancel()
        idleTask = nil
        // A suspended app may resume before the expiry task gets to run.
        if let expiry, expiry <= .now { resident = nil }
        expiry = nil
        #endif
        let output = SpeechModel.Output()
        active = (owner, output)
        defer { finishRequest() }

        let clone = cloneAudio != nil
        #if os(macOS)
        let bf16 = true
        #else
        let bf16 = clone || UserDefaults.standard.integer(forKey: "kernStrideSpeechPrecision") == 16
        #endif
        let model: SpeechModel
        if let resident, resident.configuration == configuration, resident.bf16 == bf16, resident.clone == clone {
            model = resident.model
        } else {
            resident = nil
            model = try await SpeechModel.load(configuration, mode: clone ? .clone : .customVoice(bf16: bf16))
            resident = (configuration, bf16, clone, model)
        }

        try Task.checkCancellation()
        guard !closed.withLock({ $0 }) else { throw CancellationError() }
        let voice = speaker == "auto" ? (language == "chinese" ? "vivian" : "ryan") : speaker
        if contextOwner != owner { model.resetContext() }
        contextOwner = paragraph == nil ? nil : owner
        try await model.speak(text: text, language: language, speaker: voice, paragraph: paragraph,
                              cloneAudio: cloneAudio, expandedStandaloneLetters: expandedStandaloneLetters,
                              output: output, consume: consume)
    }

    private func finishRequest() {
        active = nil
        #if os(iOS)
        let littleMemory = recheckCloneMemory && os_proc_available_memory() <= SpeechModel.minimumAvailableMemory
        if discardAfterSynthesis || littleMemory { resident = nil }
        else { startIdleTimer() }
        recheckCloneMemory = false
        #else
        if discardAfterSynthesis { resident = nil }
        #endif
        discardAfterSynthesis = false
        let ready = waiting
        waiting.removeAll()
        for request in ready { request.resume() }
    }

    func designSample(configuration: SpeechCacheAccess.Configuration, text: String, language: String,
                      instruction: String) async throws -> [Float] {
        while active != nil {
            try Task.checkCancellation()
            await withCheckedContinuation { waiting.append($0) }
        }
        try Task.checkCancellation()
        let output = SpeechModel.Output()
        active = (UUID(), output)
        defer { finishRequest() }
        // Load one weight set at a time. The designed voice is used by Base
        // only after this request has finished and released VoiceDesign.
        resident = nil
        contextOwner = nil
        let model = try await SpeechModel.load(configuration, mode: .design)
        let samples = OSAllocatedUnfairLock(initialState: [Float]())
        try await model.speak(text: text, language: language, speaker: "", paragraph: nil,
                              cloneAudio: nil, expandedStandaloneLetters: false,
                              instruction: instruction, output: output) { chunk in
            try samples.withLock { buffer in
                guard buffer.count + chunk.samples.count <= 30 * 24_000 else {
                    throw VoiceDesignError.sampleDuration
                }
                buffer.append(contentsOf: chunk.samples)
            }
        }
        let result = samples.withLock { $0 }
        guard result.count >= 24_000, result.contains(where: { abs($0) > 0.0001 }) else {
            throw VoiceDesignError.sampleDuration
        }
        return result
    }

    func stop(_ owner: UUID) {
        if let active, active.owner == owner {
            active.output.cancel { resident?.model.cancel() }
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
        #if os(macOS)
        guard let rate = Int(exactly: file.processingFormat.sampleRate), (8_000...96_000).contains(rate),
              (1...2).contains(file.processingFormat.channelCount) else {
            throw LocalTTSService.TTSError.invalidReferenceAudio
        }
        #endif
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

    #if os(macOS)
    private init(samples: [Float], transcript: String) {
        self.samples = samples
        self.transcript = transcript
    }

    // Match the Mac worker's offline transcription choice when no transcript is supplied.
    func transcribing(_ reference: VoiceCloneReference, language: String) async throws -> Self {
        let identifier = LocalTTSService.localeIdentifier(for: language)
        let requested = Locale(identifier: identifier).language
        guard let code = requested.languageCode else { return self }
        func rank(_ locale: Locale) -> Int {
            let tag = locale.identifier.replacingOccurrences(of: "_", with: "-")
            if tag.caseInsensitiveCompare(identifier) == .orderedSame { return 0 }
            if locale.language.maximalIdentifier == requested.maximalIdentifier { return 1 }
            if locale.language.script == requested.script { return 2 }
            return 3
        }
        let installed = await SpeechTranscriber.installedLocales
        guard let locale = installed.filter({ $0.language.languageCode == code }).min(by: {
            (rank($0), $0.identifier) < (rank($1), $1.identifier)
        }) else { return self }

        try Task.checkCancellation()
        let url = try reference.audioURL()
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [],
                                            attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let transcript = try await withTaskCancellationHandler {
            async let analysis: Void = startAnalysis(analyzer, file: file)
            var text = ""
            for try await result in transcriber.results where result.isFinal {
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                guard start.isFinite, end.isFinite, start >= 0, end >= start else {
                    await analyzer.cancelAndFinishNow()
                    throw LocalTTSService.TTSError.invalidReferenceAudio
                }
                text += String(result.text.characters)
            }
            try await analysis
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
        guard !transcript.isEmpty, transcript.utf8.count <= 8192, !transcript.contains("\0") else {
            throw OnDeviceSpeechError.referenceNotRecognized
        }
        return Self(samples: samples, transcript: transcript)
    }

    private func startAnalysis(_ analyzer: SpeechAnalyzer, file: AVAudioFile) async throws {
        do {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }
    #endif
}

private enum OnDeviceSpeechError: LocalizedError {
    case missingModel, missingCloneModel, invalidReferenceDuration, insufficientMemory, referenceNotRecognized

    var errorDescription: String? {
        switch self {
        case .missingModel:
            #if os(iOS)
            String(localized: "在缺省目录中找不到所选精度的 Qwen3-TTS 1.7B CustomVoice 模型和 speech_tokenizer。")
            #else
            String(localized: "在共享 HF_HOME 中找不到完整的 Qwen3-TTS 1.7B CustomVoice 模型。")
            #endif
        case .missingCloneModel:
            #if os(iOS)
            String(localized: "在缺省目录中找不到完整的 Qwen3-TTS 1.7B Base BF16 模型。")
            #else
            String(localized: "在共享 HF_HOME 中找不到完整的 Qwen3-TTS 1.7B Base BF16 模型。")
            #endif
        case .invalidReferenceDuration:
            String(localized: "参考音频需要包含 1–30 秒的语音。")
        case .insufficientMemory:
            String(localized: "Not enough memory for Qwen3-TTS. Close other apps or use Native.")
        case .referenceNotRecognized:
            String(localized: "Reference speech was not recognized. Supply its exact transcript.")
        }
    }
}

// OnDeviceQwenSpeech serializes calls. Only ks_tts_cancel may race with synthesis.
// The producer retains the handle and its security scope until Metal has stopped.
private final class SpeechModel: @unchecked Sendable {
    static let minimumAvailableMemory = 3_000_000_000
    private let handle: OpaquePointer
    private let scopedRoot: URL?
    private static let worker = DispatchQueue(label: "com.synomancer.speech.kernstride", qos: .userInitiated)

    enum Mode: Sendable {
        case customVoice(bf16: Bool)
        case clone
        case design
    }

    static func load(_ configuration: SpeechCacheAccess.Configuration, mode: Mode) async throws -> SpeechModel {
        try await withCheckedThrowingContinuation { result in
            worker.async {
                result.resume(with: Result { try SpeechModel(configuration, mode: mode) })
            }
        }
    }

    private init(_ configuration: SpeechCacheAccess.Configuration, mode: Mode) throws {
        let root = try configuration.resolve()
        let scoped = root.startAccessingSecurityScopedResource()
        do {
            #if os(iOS)
            guard os_proc_available_memory() > Self.minimumAvailableMemory else { throw OnDeviceSpeechError.insufficientMemory }
            #endif
            var error = [CChar](repeating: 0, count: 1024)
            let model: OpaquePointer?
            switch mode {
            case .customVoice(let bf16):
                guard let folder = LocalTTSService.snapshot(root, prequantized: !bf16) else {
                    throw OnDeviceSpeechError.missingModel
                }
                model = ks_tts_open(folder.path, bf16 ? KS_TTS_BF16 : KS_TTS_INT8, &error, error.count)
            case .clone:
                guard let folder = LocalTTSService.snapshot(root, voiceClone: true) else {
                    throw OnDeviceSpeechError.missingCloneModel
                }
                model = ks_tts_open_clone(folder.path, &error, error.count)
            case .design:
                guard let folder = LocalTTSService.voiceDesignSnapshot(root) else {
                    throw VoiceDesignError.missingModel
                }
                model = ks_tts_open_design(folder.path, &error, error.count)
            }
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
        private var running = false
        // Only the serial synthesis callback updates the paragraph's frame offset.
        private var frames: UInt64 = 0

        func receive(_ data: UnsafePointer<Float>, count: Int, paragraph: UInt32? = nil,
                     startFrame: UInt64? = nil) -> Int32 {
            #if os(macOS)
            // Match the desktop worker's packet boundaries and s16le playback values.
            if count > 4096 {
                for offset in stride(from: 0, to: count, by: 4096) {
                    let result = receive(data + offset, count: min(4096, count - offset), paragraph: paragraph,
                                         startFrame: startFrame.map { $0 + UInt64(offset) })
                    if result != 0 { return result }
                }
                return 0
            }
            #endif
            guard count > 0, reserve() else { return 1 }
            let sink = channel.continuation
            let raw = UnsafeBufferPointer(start: data, count: count)
            guard raw.allSatisfy(\.isFinite), startFrame == nil || startFrame == frames else {
                sink.finish(throwing: LocalTTSService.TTSError.invalidAudio)
                return 1
            }
            #if os(macOS)
            let samples = raw.map { sample in
                let encoded = Int((min(1, max(-1, sample)) * 32768).rounded())
                return Float(Int16(clamping: encoded)) / 32768
            }
            #else
            let samples = Array(raw)
            #endif
            frames += UInt64(count)
            if case .terminated = sink.yield(.init(samples: samples, sampleRate: 24000, paragraph: paragraph)) { return 1 }
            return 0
        }

        func beginRequest(_ prepare: () -> Void) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            guard !cancelled else { return false }
            prepare()
            running = true
            return true
        }

        func endRequest() {
            condition.lock()
            running = false
            condition.unlock()
        }

        func checkCancellation() throws {
            condition.lock()
            defer { condition.unlock() }
            if cancelled { throw CancellationError() }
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

        func cancel(_ interrupt: () -> Void) {
            condition.lock()
            cancelled = true
            // A cancellation from a finished stream cannot interrupt the next caller of the resident model.
            if running { interrupt() }
            condition.broadcast()
            condition.unlock()
            channel.continuation.finish(throwing: CancellationError())
        }
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?, cloneAudio: CloneAudio?,
               expandedStandaloneLetters: Bool, instruction: String? = nil, output: Output,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try Task.checkCancellation()
        Self.worker.async { [self] in
            var error = [CChar](repeating: 0, count: 1024)
            let result = withExtendedLifetime(output) { () -> Int32 in
                let started = output.beginRequest {
                    #if os(macOS)
                    ks_tts_arm_request(handle)
                    #else
                    if instruction != nil { ks_tts_arm_request(handle) }
                    #endif
                }
                guard started else { return 1 }
                defer { output.endRequest() }
                let context = Unmanaged.passUnretained(output).toOpaque()
                if let instruction {
                    return ks_tts_speak_design(handle, text, language, instruction, { context, data, count in
                        guard let context, let data else { return 1 }
                        return Unmanaged<Output>.fromOpaque(context).takeUnretainedValue().receive(data, count: count)
                    }, context, &error, error.count)
                }
                #if os(macOS)
                let receive: ks_tts_paragraph_pcm = { context, id, start, data, count in
                    guard let context, let data else { return 1 }
                    return Unmanaged<Output>.fromOpaque(context).takeUnretainedValue()
                        .receive(data, count: count, paragraph: id == 0 ? nil : id, startFrame: start)
                }
                let samples = cloneAudio?.samples ?? []
                let transcript = cloneAudio?.transcript ?? ""
                let errorCapacity = error.count
                return samples.withUnsafeBufferPointer { samples in
                    ks_tts_speak_reader(handle, text, language, speaker, paragraph ?? 0,
                                        expandedStandaloneLetters ? 1 : 0,
                                        cloneAudio == nil ? nil : samples.baseAddress, samples.count,
                                        transcript, receive, context, &error, errorCapacity)
                }
                #else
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
                #endif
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
                    try output.checkCancellation()
                    guard chunk.paragraph == paragraph else { throw LocalTTSService.TTSError.invalidAudio }
                    try await consume(chunk)
                    output.consumed()
                    received = true
                }
                try Task.checkCancellation()
                guard received else { throw LocalTTSService.TTSError.invalidAudio }
            } catch {
                output.cancel { cancel() }
                await withCheckedContinuation { done in Self.worker.async { done.resume() } }
                throw error
            }
        } onCancel: {
            output.cancel { self.cancel() }
        }
    }
}
#endif
