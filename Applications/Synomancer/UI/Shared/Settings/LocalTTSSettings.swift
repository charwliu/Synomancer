import SwiftUI
import AVFoundation
#if os(macOS) || os(iOS)
import UniformTypeIdentifiers
#endif

struct LocalTTSSettings: View {
    @Binding var voiceIdentifier: String
    let voices: [AVSpeechSynthesisVoice]
    let openVoiceSettings: () -> Void

    @AppStorage(SpeechEngine.preferenceKey) private var engine = SpeechEngine.native
    @AppStorage(KernStrideSpeechModel.preferenceKey) private var model = KernStrideSpeechModel.defaultSelection
    @AppStorage("localTTSSpeaker") private var speaker = "auto"
    @AppStorage("localTTSLanguage") private var language = "auto"
    @AppStorage(AutomaticResponseSpeech.enabledKey) private var automaticReadAloud = false
    #if os(macOS)
    @AppStorage(VoiceCloneReference.audioNameKey) private var referenceName = ""
    @AppStorage(VoiceCloneReference.transcriptKey) private var referenceTranscript = ""
    @State private var choosingReference = false
    @State private var referenceError: String?
    #endif
    #if os(iOS)
    @AppStorage("kernStrideSpeechPrecision") private var precision = 8
    @State private var modelFolder = SpeechCacheAccess.onDeviceSpeechConfiguration().path
    @State private var choosingModel = false
    @State private var modelError: String?
    #endif

    private var usesQwen: Bool {
        #if os(macOS)
        engine == .kernStride && model != .system
        #elseif os(iOS) && !targetEnvironment(simulator)
        UIDevice.current.userInterfaceIdiom == .pad && engine == .localQwen
        #else
        false
        #endif
    }

    var body: some View {
        Section("Read Aloud") {
            Toggle("自动朗读", isOn: $automaticReadAloud)
            Text("回答完成后自动朗读正式答案")
                .font(.caption).foregroundStyle(.secondary)
            #if os(macOS)
            Picker("Reading Engine", selection: $engine) {
                Text("Native").tag(SpeechEngine.native)
                Text(verbatim: "KernStride").tag(SpeechEngine.kernStride)
            }
            if engine == .kernStride {
                Picker("Speech Model", selection: $model) {
                    Text("System Voice").tag(KernStrideSpeechModel.system)
                    Text("KernStride · Qwen3-TTS 1.7B").tag(KernStrideSpeechModel.qwen3TTS)
                    Text("Qwen3-TTS 声音克隆").tag(KernStrideSpeechModel.qwen3TTSClone)
                }
            }
            #elseif os(iOS) && !targetEnvironment(simulator)
            if UIDevice.current.userInterfaceIdiom == .pad {
                Picker("Reading Engine", selection: $engine) {
                    Text(verbatim: "Native").tag(SpeechEngine.native)
                    Text("KernStride · Qwen3-TTS 1.7B").tag(SpeechEngine.localQwen)
                }
            }
            #endif
            if usesQwen {
                Picker("Language", selection: $language) {
                    Text("Automatic (Chinese / English)").tag("auto")
                    Text("Chinese").tag("chinese")
                    Text("English").tag("english")
                }
                #if os(macOS)
                if model == .qwen3TTSClone {
                    LabeledContent("参考音频", value: referenceName.isEmpty ? String(localized: "未选择") : referenceName)
                    Button("选择参考音频…") { choosingReference = true }
                    TextField("参考音频逐字稿", text: $referenceTranscript, axis: .vertical)
                        .lineLimit(3...6)
                    Text("使用 1–30 秒的参考音频。填写与音频对应的逐字稿，留空时尝试离线转写。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("声音克隆使用共享 HF_HOME 中的 Qwen3-TTS 1.7B Base 模型。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    speakerPicker
                    Text("Uses CustomVoice model and speech-tokenizer weights from the shared HF_HOME cache. No automatic model download.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                #else
                speakerPicker
                #endif
                #if os(iOS)
                Picker("Inference precision", selection: $precision) {
                    Text(verbatim: "INT8").tag(8)
                    Text(verbatim: "BF16").tag(16)
                }
                Text("Choose the Qwen3-TTS 1.7B CustomVoice folder with speech_tokenizer. INT8 uses prequantized model.int8.safetensors. BF16 uses model.safetensors.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Choose Qwen3-TTS Model Folder…") { choosingModel = true }
                if modelFolder != SpeechCacheAccess.defaultPath {
                    Text(verbatim: URL(fileURLWithPath: modelFolder).lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary)
                }
                #endif
            } else {
                Picker("Voice", selection: $voiceIdentifier) {
                    ForEach(voices, id: \.identifier) { voice in
                        Text(voice.prettyName).tag(voice.identifier)
                    }
                }
                #if os(macOS)
                Text("Download voices by going to Settings > Accessibility > Spoken Content > System Voice > Manage Voices.")
                    .font(.caption).foregroundStyle(.secondary)
                #else
                Text("Download voices by going to Settings > Accessibility > Spoken Content > Voices.")
                    .font(.caption).foregroundStyle(.secondary)
                #endif
                Button("Open Settings", action: openVoiceSettings)
            }
        }
        #if os(macOS)
        .fileImporter(isPresented: $choosingReference, allowedContentTypes: [.audio]) { result in
            do {
                try VoiceCloneReference.saveAudio(result.get())
            } catch { referenceError = error.localizedDescription }
        }
        .alert("Qwen3-TTS 声音克隆", isPresented: Binding(get: { referenceError != nil }, set: { if !$0 { referenceError = nil } })) {
            Button("OK") { referenceError = nil }
        } message: { Text(referenceError ?? "") }
        #elseif os(iOS)
        .fileImporter(isPresented: $choosingModel, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                let accessing = folder.startAccessingSecurityScopedResource()
                defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
                try SpeechCacheAccess.saveOnDeviceSpeechFolder(folder)
                modelFolder = SpeechCacheAccess.onDeviceSpeechConfiguration().path
            } catch { modelError = error.localizedDescription }
        }
        .alert("Qwen3-TTS", isPresented: Binding(get: { modelError != nil }, set: { if !$0 { modelError = nil } })) {
            Button("OK") { modelError = nil }
        } message: { Text(modelError ?? "") }
        #endif
    }

    private var speakerPicker: some View {
        Picker("Speaker", selection: $speaker) {
            Text("Automatic").tag("auto")
            ForEach(["vivian", "serena", "uncle_fu", "ryan", "aiden", "ono_anna", "sohee", "eric", "dylan"], id: \.self) {
                Text($0).tag($0)
            }
        }
    }
}
