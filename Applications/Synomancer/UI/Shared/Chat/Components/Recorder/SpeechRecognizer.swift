import AVFoundation
import Combine
import Foundation

private actor LocalSpeechModel {
    static let shared = LocalSpeechModel()

    func transcribe(samples: [Float], sampleRate: Int) throws -> String {
        let folder = try KernStride.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("recording.wav")
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData else { throw SpeechRecognizer.RecordingError.couldNotRecord }
        buffer.frameLength = buffer.frameCapacity
        channel[0].update(from: samples, count: samples.count)
        let audio = try AVAudioFile(forWriting: file, settings: format.settings)
        try audio.write(from: buffer)
        audio.close()
        let language = Locale(identifier: Locale.preferredLanguages.first ?? "zh-CN")
        let code = language.language.languageCode?.identifier ?? "zh"
        let region = language.region?.identifier ?? (code == "zh" ? "CN" : "US")
        let data = try KernStride.media(["speech", "transcribe", "--input", file.path,
            "--locale", code + "-" + region], in: folder)
        for line in data.split(separator: 10).reversed() {
            if let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
               event["type"] as? String == "speech.completed", let text = event["text"] as? String { return text }
        }
        throw SpeechRecognizer.RecordingError.modelUnavailable
    }
}

@MainActor
final class SpeechRecognizer: ObservableObject {
    enum Phase { case idle, preparing, recording, transcribing }
    enum RecordingError: LocalizedError {
        case microphoneDenied, couldNotRecord, modelBusy, modelUnavailable, invalidCache
        var errorDescription: String? {
            switch self {
            case .microphoneDenied: return "Microphone access is required for voice input. Enable it in System Settings."
            case .couldNotRecord: return "Unable to start microphone recording."
            case .modelBusy: return "The speech model is loading. Please try again shortly."
            case .invalidCache: return "The selected speech model cache is unavailable or incomplete. Check HF_HOME and authorize its folder in Settings."
            case .modelUnavailable: return "The local speech model is not ready."
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var transcript = ""
    @Published private(set) var preparationProgress: Double = 0
    @Published var errorMessage: String?
    private var audioEngine: AVAudioEngine?
    private var audioBuffer: StreamingSpeechBuffer?
    private var streamingTask: Task<Void, Never>?
    private var transcriptState = StreamingSpeechTranscript()
    private var onUpdate: (@Sendable @MainActor (String) -> Void)?

    func startRecording(onUpdate: @escaping @Sendable @MainActor (String) -> Void) async -> Bool {
        guard phase == .idle else { return false }
        phase = .preparing
        preparationProgress = 0
        transcript = ""
        transcriptState = StreamingSpeechTranscript()
        self.onUpdate = onUpdate
        errorMessage = nil
        do {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw RecordingError.microphoneDenied
            }
            try Task.checkCancellation()
            preparationProgress = 1
            try Task.checkCancellation()
#if os(iOS) || os(visionOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
#endif
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw RecordingError.couldNotRecord
            }
            let buffer = StreamingSpeechBuffer(sampleRate: Int(format.sampleRate))
            let tap: AVAudioNodeTapBlock = { pcm, _ in
                guard let channels = pcm.floatChannelData else { return }
                let frames = Int(pcm.frameLength)
                let count = Int(pcm.format.channelCount)
                var mono = [Float](repeating: 0, count: frames)
                for channel in 0..<count {
                    for frame in 0..<frames { mono[frame] += channels[channel][frame] / Float(count) }
                }
                buffer.append(mono)
            }
            if #available(macOS 27, iOS 27, visionOS 27, *) {
                try input.__installTap(onBus: 0, bufferSize: 4096, format: format, error: (), block: tap)
            } else {
                input.installTap(onBus: 0, bufferSize: 4096, format: format, block: tap)
            }
            audioEngine = engine
            audioBuffer = buffer
            engine.prepare()
            try engine.start()
            phase = .recording
            streamingTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(2))
                        guard let self, self.phase == .recording else { return }
                        try await self.updateTranscript(final: false)
                    } catch {
                        guard let self else { return }
                        if !(error is CancellationError) {
                            self.cancelRecording()
                            self.errorMessage = error.localizedDescription
                        }
                        return
                    }
                }
            }
            return true
        } catch {
            cancelRecording()
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
            return false
        }
    }

    private func updateTranscript(final: Bool) async throws {
        guard let buffer = audioBuffer else { return }
        let snapshot = buffer.snapshot()
        guard !snapshot.samples.isEmpty else { return }
        if !snapshot.hasSpeech {
            buffer.discard(through: snapshot.endFrame)
            return
        }
        // Short initial fragments wait for more context, except when stopped.
        guard final || snapshot.samples.count >= snapshot.sampleRate else { return }
        let text = try await LocalSpeechModel.shared.transcribe(
            samples: snapshot.samples, sampleRate: snapshot.sampleRate)
        try Task.checkCancellation()
        guard phase == .recording || phase == .transcribing else { return }
        let commit = final || snapshot.hasSilentTail || snapshot.samples.count >= 15 * snapshot.sampleRate
        transcript = transcriptState.update(partial: text, commit: commit)
        if !text.isEmpty { onUpdate?(transcript) }
        if commit { buffer.discard(through: snapshot.endFrame) }
    }

    func finishRecording() async -> String? {
        guard phase == .recording else { return nil }
        phase = .transcribing
        stopCapture()
        let pending = streamingTask
        pending?.cancel()
        streamingTask = nil
        // Drain the previous decode before finalizing to avoid duplicate commits.
        await pending?.value
        defer {
            audioBuffer = nil
            onUpdate = nil
            phase = .idle
        }
        do {
            try await updateTranscript(final: true)
            return transcript
        } catch {
            if !(error is CancellationError) { errorMessage = error.localizedDescription }
            return nil
        }
    }

    func cancelRecording() {
        streamingTask?.cancel()
        streamingTask = nil
        stopCapture()
        audioBuffer = nil
        onUpdate = nil
        phase = .idle
    }

    private func stopCapture() {
        if let audioEngine {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
        deactivateAudioSession()
    }

    private func deactivateAudioSession() {
#if os(iOS) || os(visionOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
#endif
    }
}
