#if os(macOS) || os(iOS)
import AVFoundation
import Combine
import Foundation
import Speech

@MainActor
final class VoiceCloneAudioControls: NSObject, ObservableObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    enum Phase { case idle, preparing, recording, transcribing }
    typealias Language = VoiceCloneReference.ReferenceLanguage
    typealias SaveRecording = @MainActor (URL, String?) throws -> Void

    private struct Recording {
        let language: Language
        let transcript: String?
        let save: SaveRecording?
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var previewURL: URL?
    private(set) var previewLanguage: Language?
    var isPreviewing: Bool { previewURL != nil }
    @Published var errorMessage: String?

    private var recorder: AVAudioRecorder?
    private var recording: Recording?
    private var player: AVAudioPlayer?
    private var previewScope: URL?
    private var operation: Task<Void, Never>?
    #if os(iOS)
    private var previousCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    #endif

    func startRecording(language: Language, transcript: String = "", save: SaveRecording? = nil) {
        guard phase == .idle else { return }
        guard !SpeechSynthesizer.shared.isSpeaking else {
            errorMessage = RecordingError.playbackActive.localizedDescription
            return
        }
        let recording: Recording
        do {
            recording = try Recording(language: language, transcript: VoiceCloneReference.normalizedTranscript(transcript),
                                      save: save)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        stopPreview()
        errorMessage = nil
        phase = .preparing
        operation = Task { [weak self] in
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard let self, !Task.isCancelled else { return }
            do {
                guard allowed else { throw RecordingError.microphoneDenied }
                try beginRecording(recording)
            } catch {
                phase = .idle
                restorePlaybackSession()
                errorMessage = error.localizedDescription
            }
        }
    }

    private func beginRecording(_ recording: Recording) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        previousCategory = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(.playAndRecord, mode: .default, options: .defaultToSpeaker)
        try session.setActive(true)
        #endif
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        do {
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 24_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16
            ])
            recorder.delegate = self
            guard recorder.record(forDuration: 30) else { throw RecordingError.captureFailed }
            self.recorder = recorder
            self.recording = recording
            phase = .recording
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func finishRecording() {
        completeRecording(successfully: true)
    }

    private func completeRecording(successfully: Bool) {
        guard let recorder, let recording else { return }
        self.recorder = nil
        self.recording = nil
        recorder.delegate = nil
        recorder.stop()
        restorePlaybackSession()
        phase = .idle
        defer { try? FileManager.default.removeItem(at: recorder.url) }
        do {
            guard successfully else { throw RecordingError.captureFailed }
            let file = try AVAudioFile(forReading: recorder.url)
            guard Double(file.length) / file.processingFormat.sampleRate >= 1 else { throw RecordingError.tooShort }
            let manager = FileManager.default
            let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
            let folder = support.appendingPathComponent("Synomancer/VoiceCloneReferences", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let saved = folder.appendingPathComponent(recorder.url.lastPathComponent)
            try manager.moveItem(at: recorder.url, to: saved)
            do {
                if let save = recording.save {
                    try save(saved, recording.transcript)
                } else {
                    try VoiceCloneReference.saveAudio(saved, transcript: recording.transcript, language: recording.language)
                    UserDefaults.standard.set(String(localized: "录制的参考音频"), forKey: VoiceCloneReference.audioNameKey)
                }
            } catch {
                try? manager.removeItem(at: saved)
                throw error
            }
            if recording.transcript == nil {
                if let save = recording.save {
                    transcribeReference(saved, language: recording.language) { text in try save(saved, text) }
                } else {
                    generateTranscript(language: recording.language)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func generateTranscript(language: Language) {
        guard phase == .idle, let bookmark = UserDefaults.standard.data(forKey: VoiceCloneReference.audioBookmarkKey) else { return }
        do {
            let url = try SpeechCacheAccess.resolveBookmark(bookmark)
            transcribeReference(url, language: language) { text in
                if UserDefaults.standard.data(forKey: VoiceCloneReference.audioBookmarkKey) == bookmark {
                    UserDefaults.standard.set(text, forKey: VoiceCloneReference.transcriptKey)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func transcribeReference(_ url: URL, language: Language, save: @escaping @MainActor (String) throws -> Void) {
        stopPreview()
        errorMessage = nil
        phase = .transcribing
        operation = Task { [weak self] in
            do {
                let text = try await Self.transcribe(url, language: language)
                try Task.checkCancellation()
                try save(text)
            } catch {
                if !Task.isCancelled { self?.errorMessage = error.localizedDescription }
            }
            if !Task.isCancelled { self?.phase = .idle }
        }
    }

    private static func transcribe(_ url: URL, language: Language) async throws -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url)
        guard (1...30).contains(Double(file.length) / file.processingFormat.sampleRate) else {
            throw RecordingError.invalidDuration
        }
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language.rawValue)) else {
            throw RecordingError.transcriptionUnavailable
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await installation.downloadAndInstall()
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        return try await withTaskCancellationHandler {
            do {
                try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
                var transcript = ""
                for try await result in transcriber.results where result.isFinal {
                    transcript += String(result.text.characters)
                }
                let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw RecordingError.emptyTranscript }
                return text
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    func preview(reference: VoiceCloneReference? = nil, language: Language? = nil) {
        startPreview(language: language) {
            let url = try (reference ?? VoiceCloneReference.selected(in: .standard)).audioURL()
            if url.startAccessingSecurityScopedResource() { previewScope = url }
            return (url, try AVAudioPlayer(contentsOf: url))
        }
    }

    func preview(_ data: Data, identifiedBy url: URL) {
        startPreview { (url, try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)) }
    }

    private func startPreview(language: Language? = nil, _ makePlayer: () throws -> (URL, AVAudioPlayer)) {
        guard phase == .idle else { return }
        guard !SpeechSynthesizer.shared.isSpeaking else {
            errorMessage = RecordingError.playbackActive.localizedDescription
            return
        }
        stopPreview()
        errorMessage = nil
        do {
            let (url, player) = try makePlayer()
            player.delegate = self
            guard player.play() else { throw RecordingError.previewFailed }
            self.player = player
            previewLanguage = language
            previewURL = url
        } catch {
            stopPreview()
            errorMessage = error.localizedDescription
        }
    }

    func stopPreview() {
        player?.stop()
        player = nil
        previewScope?.stopAccessingSecurityScopedResource()
        previewScope = nil
        previewLanguage = nil
        previewURL = nil
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        stopPreview()
        recording = nil
        if let recorder {
            self.recorder = nil
            recorder.delegate = nil
            recorder.stop()
            try? FileManager.default.removeItem(at: recorder.url)
        }
        restorePlaybackSession()
        phase = .idle
    }

    private func restorePlaybackSession() {
        #if os(iOS)
        guard let (category, mode, options) = previousCategory else { return }
        previousCategory = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(category, mode: mode, options: options)
        #endif
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let id = ObjectIdentifier(recorder)
        Task { @MainActor [weak self] in
            guard let self, let recorder = self.recorder, ObjectIdentifier(recorder) == id else { return }
            completeRecording(successfully: flag)
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let player = self.player, ObjectIdentifier(player) == id else { return }
            stopPreview()
            if !flag { errorMessage = RecordingError.previewFailed.localizedDescription }
        }
    }

    private enum RecordingError: LocalizedError {
        case microphoneDenied, captureFailed, tooShort, invalidDuration
        case transcriptionUnavailable, emptyTranscript, previewFailed, playbackActive

        var errorDescription: String? {
            switch self {
            case .microphoneDenied: String(localized: "请在系统设置中允许思诺曼使用麦克风。")
            case .captureFailed: String(localized: "无法录制参考音频。")
            case .tooShort: String(localized: "请录制至少 1 秒的参考音频。")
            case .invalidDuration: String(localized: "参考音频需为 1–30 秒。")
            case .transcriptionUnavailable: String(localized: "此设备无法转写所选语言。你仍可手动填写逐字稿。")
            case .emptyTranscript: String(localized: "未识别到语音。可以重新录制或手动填写逐字稿。")
            case .playbackActive: String(localized: "请先停止当前朗读。")
            case .previewFailed: String(localized: "无法播放参考音频。")
            }
        }
    }
}
#endif
