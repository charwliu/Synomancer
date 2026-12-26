#if (os(macOS) && canImport(KernStrideTTS)) || (os(iOS) && !targetEnvironment(simulator))
import AVFoundation
import SwiftUI
#if os(iOS)
import UniformTypeIdentifiers
#endif

enum VoiceDesignError: LocalizedError {
    case missingModel, sampleDuration

    var errorDescription: String? {
        switch self {
        case .missingModel:
            #if os(iOS)
            String(localized: "请在声音设计中选择完整的 Qwen3-TTS-12Hz-1.7B-VoiceDesign BF16 模型文件夹。")
            #else
            String(localized: "在共享 HF_HOME 中找不到完整的 Qwen3-TTS-12Hz-1.7B-VoiceDesign BF16 模型。")
            #endif
        case .sampleDuration:
            String(localized: "克隆参考需要 1–30 秒的有效语音。请调整样音逐字稿后重试。")
        }
    }
}

struct VoiceDesignSettings: View {
    @ObservedObject var referenceAudio: VoiceCloneAudioControls
    @Environment(\.dismiss) private var dismiss
    @State private var instruction = ""
    @State private var transcript = Self.defaultTranscript(for: .chinese)
    @State private var language = VoiceCloneAudioControls.Language.chinese
    @State private var generation: Task<Void, Never>?
    @State private var draft: Sample?
    @State private var errorMessage: String?
    @State private var saved = false
    #if os(iOS)
    @State private var selectingModel = false
    @State private var modelConfiguration = SpeechCacheAccess.onDeviceVoiceDesignConfiguration()
    #endif

    private struct Sample {
        let url: URL
        let transcript: String
        let audio: Data

        init(samples: [Float], transcript: String) throws {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("VoiceDesign-\(UUID().uuidString).wav")
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.floatChannelData?[0] else {
                throw LocalTTSService.TTSError.invalidAudio
            }
            buffer.frameLength = buffer.frameCapacity
            samples.withUnsafeBufferPointer { source in
                if let address = source.baseAddress { channel.update(from: address, count: source.count) }
            }
            defer { try? FileManager.default.removeItem(at: url) }
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            file.close()
            audio = try Data(contentsOf: url)
            self.url = url
            self.transcript = transcript
        }

        @MainActor func save() throws {
            let directory = URL.applicationSupportDirectory.appendingPathComponent("Synomancer/VoiceCloneReferences",
                                                                                    isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(url.lastPathComponent)
            try audio.write(to: destination, options: .atomic)
            do {
                try VoiceCloneReference.saveAudio(destination, transcript: transcript)
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        }
    }

    private static func defaultTranscript(for language: VoiceCloneAudioControls.Language) -> String {
        switch language {
        case .chinese: "傍晚的风轻轻吹过河面。我们沿着石板路慢慢走，听见远处有人在说话。"
        case .english: "A gentle breeze drifted across the river. We took our time on the old stone path, listening to voices in the distance."
        }
    }

    var body: some View {
        Form {
            Section("声音设计（BF16）") {
                designFields
            }
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .formStyle(.grouped)
        #if os(macOS)
        .frame(width: 520, height: 400)
        #else
        .fileImporter(isPresented: $selectingModel, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                let scoped = folder.startAccessingSecurityScopedResource()
                defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                guard LocalTTSService.voiceDesignSnapshot(folder) != nil else { throw VoiceDesignError.missingModel }
                try SpeechCacheAccess.saveOnDeviceVoiceDesignFolder(folder)
                modelConfiguration = SpeechCacheAccess.onDeviceVoiceDesignConfiguration()
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        #endif
        .onDisappear {
            generation?.cancel()
            clearDraft()
        }
    }

    @ViewBuilder private var designFields: some View {
        #if os(iOS)
        Button("选择 VoiceDesign 模型文件夹…") { selectingModel = true }
            .disabled(generation != nil)
        if modelConfiguration.path != SpeechCacheAccess.defaultPath {
            Text(verbatim: URL(fileURLWithPath: modelConfiguration.path).lastPathComponent)
                .font(.caption).foregroundStyle(.secondary)
        }
        #endif
        TextField("音色描述", text: $instruction, axis: .vertical)
            .lineLimit(2...4)
        Picker("样音语言", selection: $language) {
            Text("Chinese").tag(VoiceCloneAudioControls.Language.chinese)
            Text("English").tag(VoiceCloneAudioControls.Language.english)
        }
        .onChange(of: language) { previous, current in
            if transcript == Self.defaultTranscript(for: previous) {
                transcript = Self.defaultTranscript(for: current)
            }
        }
        TextField("样音逐字稿", text: $transcript, axis: .vertical)
            .lineLimit(2...4)
        HStack {
            if let generation {
                ProgressView().controlSize(.small)
                Button("取消", role: .cancel) { generation.cancel() }
            } else {
                Button("生成样音", action: generate)
                    .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              referenceAudio.phase != .idle)
                if let draft {
                    let isPlaying = referenceAudio.previewURL == draft.url
                    Button(isPlaying ? "停止试听" : "试听样音") {
                        if isPlaying { referenceAudio.stopPreview() }
                        else { referenceAudio.preview(draft.audio, identifiedBy: draft.url) }
                    }
                    .disabled(referenceAudio.phase != .idle)
                    Button("保存为克隆参考") { save(draft) }
                        .disabled(saved || referenceAudio.phase != .idle)
                }
            }
        }
        if let draft, draft.transcript != transcript.trimmingCharacters(in: .whitespacesAndNewlines) {
            LabeledContent("已生成样音的逐字稿") { Text(verbatim: draft.transcript) }
        }
        if saved {
            Text("样音和逐字稿已设为当前克隆参考。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let errorMessage = errorMessage ?? referenceAudio.errorMessage {
            Text(verbatim: errorMessage).font(.caption).foregroundStyle(.red)
        }
    }

    private func generate() {
        let instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let transcript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard instruction.utf8.count <= 8_192, transcript.utf8.count <= 8_192,
              !instruction.contains("\0"), !transcript.contains("\0") else {
            errorMessage = String(localized: "音色描述和样音逐字稿各限 8,192 字节，且不能包含空字符。")
            return
        }
        #if os(iOS)
        SpeechCacheAccess.excludeManagedSpeechModelsFromBackup()
        let configuration = modelConfiguration
        #else
        let configuration = SpeechCacheAccess.configuration()
        #endif
        let language = language == .chinese ? "chinese" : "english"
        errorMessage = nil
        referenceAudio.errorMessage = nil
        clearDraft()
        generation = Task {
            defer { generation = nil }
            do {
                let samples = try await OnDeviceQwenSpeechSession.designSample(configuration: configuration,
                                                                              text: transcript, language: language,
                                                                              instruction: instruction)
                try Task.checkCancellation()
                draft = try Sample(samples: samples, transcript: transcript)
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func save(_ draft: Sample) {
        do {
            if referenceAudio.previewURL == draft.url { referenceAudio.stopPreview() }
            try draft.save()
            saved = true
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func clearDraft() {
        if let draft, referenceAudio.previewURL == draft.url {
            referenceAudio.stopPreview()
        }
        draft = nil
        saved = false
    }
}
#endif
