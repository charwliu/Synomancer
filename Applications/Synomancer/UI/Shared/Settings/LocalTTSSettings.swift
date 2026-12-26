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
    #if os(macOS) || os(iOS)
    @AppStorage(VoiceCloneReference.audioBookmarkKey) private var referenceBookmark: Data?
    @AppStorage(VoiceCloneReference.audioNameKey) private var referenceName = ""
    @AppStorage(VoiceCloneReference.transcriptKey) private var referenceTranscript = ""
    @AppStorage(VoiceCloneReference.builtInModeKey) private var builtInReferenceMode = VoiceCloneReference.BuiltInMode.automatic
    private enum ImportKind { case reference, model, cloneModel }
    @State private var importKind = ImportKind.reference
    @State private var isImporting = false
    @State private var importError: String?
    @StateObject private var referenceAudio = VoiceCloneAudioControls()
    @State private var referenceLanguage = VoiceCloneAudioControls.Language.chinese
    @Environment(\.scenePhase) private var scenePhase
    #endif
    #if (os(macOS) && canImport(KernStrideTTS)) || (os(iOS) && !targetEnvironment(simulator))
    @State private var showingVoiceDesign = false
    #endif
    #if os(iOS)
    @AppStorage("kernStrideSpeechPrecision") private var precision = 8
    @State private var modelFolder = SpeechCacheAccess.onDeviceSpeechConfiguration().path
    @State private var cloneFolder = SpeechCacheAccess.onDeviceSpeechConfiguration(voiceClone: true).path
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
                if engine == .localQwen {
                    Picker("Speech Model", selection: $model) {
                        Text("KernStride · Qwen3-TTS 1.7B").tag(KernStrideSpeechModel.qwen3TTS)
                        Text("Qwen3-TTS 声音克隆").tag(KernStrideSpeechModel.qwen3TTSClone)
                    }
                }
            }
            #endif
            if usesQwen {
                Picker("Language", selection: $language) {
                    Text("Automatic (Chinese / English)").tag("auto")
                    Text("Chinese").tag("chinese")
                    Text("English").tag("english")
                }
                #if os(macOS) || os(iOS)
                if model == .qwen3TTSClone {
                    cloneSettings
                        .onDisappear { referenceAudio.cancel() }
                        .onChange(of: scenePhase) { _, phase in
                            if phase == .background { referenceAudio.cancel() }
                        }
                        .onChange(of: referenceBookmark) { _, _ in referenceAudio.stopPreview() }
                } else {
                    speakerPicker
                    #if os(macOS)
                    Text("Uses CustomVoice model and speech-tokenizer weights from the shared HF_HOME cache. No automatic model download.")
                        .font(.caption).foregroundStyle(.secondary)
                    #else
                    Picker("Inference precision", selection: $precision) {
                        Text(verbatim: "INT8").tag(8)
                        Text(verbatim: "BF16").tag(16)
                    }
                    Text("Choose the Qwen3-TTS 1.7B CustomVoice folder with speech_tokenizer. INT8 uses prequantized model.int8.safetensors. BF16 uses model.safetensors.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Choose Qwen3-TTS Model Folder…") { beginImport(.model) }
                    if modelFolder != SpeechCacheAccess.defaultPath {
                        Text(verbatim: URL(fileURLWithPath: modelFolder).lastPathComponent)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    #endif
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
        #if os(macOS) || os(iOS)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [importKind == .reference ? .audio : .folder]) { result in
            do {
                let url = try result.get()
                if importKind == .reference {
                    try VoiceCloneReference.saveAudio(url)
                    return
                }
                #if os(iOS)
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                let voiceClone = importKind == .cloneModel
                try SpeechCacheAccess.saveOnDeviceSpeechFolder(url, voiceClone: voiceClone)
                if voiceClone { cloneFolder = url.path }
                else { modelFolder = url.path }
                #endif
            } catch { importError = error.localizedDescription }
        }
        .alert("Qwen3-TTS", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: { Text(importError ?? "") }
        #endif
    }

    #if os(macOS) || os(iOS)
    private func beginImport(_ kind: ImportKind) {
        importKind = kind
        isImporting = true
    }

    @ViewBuilder private var cloneSettings: some View {
        let modes = VoiceCloneReference.BuiltInMode.allCases.filter { VoiceCloneReference.builtIn($0) != nil }
        let selection = Binding(
            get: { modes.contains(builtInReferenceMode) ? builtInReferenceMode : .automatic },
            set: { builtInReferenceMode = $0 })
        let builtIn = VoiceCloneReference.builtIn(selection.wrappedValue)
        let usesBuiltIn = referenceBookmark == nil && builtIn != nil
        if usesBuiltIn {
            Picker("参考音频", selection: selection) {
                ForEach(modes, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .disabled(referenceAudio.phase != .idle || referenceAudio.isPreviewing)
        } else {
            LabeledContent("参考音频", value: referenceName.isEmpty ? String(localized: "未选择") : referenceName)
        }
        HStack {
            Button("选择参考音频…") { beginImport(.reference) }
                .disabled(referenceAudio.phase != .idle)
            if referenceBookmark != nil || usesBuiltIn {
                Button(referenceAudio.isPreviewing ? "停止试听" : "试听参考音频") {
                    if referenceAudio.isPreviewing { referenceAudio.stopPreview() }
                    else { referenceAudio.preview() }
                }
                .disabled(referenceAudio.phase != .idle)
            }
        }
        Picker("转写语言", selection: $referenceLanguage) {
            Text("Chinese").tag(VoiceCloneAudioControls.Language.chinese)
            Text("English").tag(VoiceCloneAudioControls.Language.english)
        }
        .disabled(referenceAudio.phase != .idle)
        HStack {
            switch referenceAudio.phase {
            case .recording:
                Button("停止录制并转写") { referenceAudio.finishRecording() }
                Button("取消录制", role: .cancel) { referenceAudio.cancel() }
            case .preparing, .transcribing:
                ProgressView().controlSize(.small)
                Text(referenceAudio.phase == .preparing ? "准备录制…" : "正在生成逐字稿…")
                Button("取消", role: .cancel) { referenceAudio.cancel() }
            case .idle:
                Button("录制参考音频") { referenceAudio.startRecording(language: referenceLanguage) }
                if referenceBookmark != nil {
                    Button("生成逐字稿") { referenceAudio.generateTranscript(language: referenceLanguage) }
                }
            }
        }
        if let message = referenceAudio.errorMessage {
            Text(verbatim: message).font(.caption).foregroundStyle(.red)
        }
        if usesBuiltIn, let transcript = builtIn?.transcript {
            LabeledContent("参考音频逐字稿") {
                Text(verbatim: transcript).foregroundStyle(.secondary)
            }
        } else {
            TextField("参考音频逐字稿", text: $referenceTranscript, axis: .vertical)
                .lineLimit(3...6)
                .disabled(referenceAudio.phase != .idle)
            if builtIn != nil {
                Button("使用内置参考音色") { VoiceCloneReference.useBuiltIn() }
                    .disabled(referenceAudio.phase != .idle)
            }
        }
        #if os(macOS)
        Text("使用 1–30 秒的参考音频。填写与音频对应的逐字稿，留空时尝试离线转写。")
            .font(.caption).foregroundStyle(.secondary)
        Text("声音克隆使用共享 HF_HOME 中的 Qwen3-TTS 1.7B Base 模型。")
            .font(.caption).foregroundStyle(.secondary)
        #else
        Text("使用 1–30 秒的参考音频。填写与音频对应的逐字稿，留空时仅使用参考音色。")
            .font(.caption).foregroundStyle(.secondary)
        Button("选择 Qwen3-TTS Base 模型文件夹…") { beginImport(.cloneModel) }
        if cloneFolder != SpeechCacheAccess.defaultPath {
            Text(verbatim: URL(fileURLWithPath: cloneFolder).lastPathComponent)
                .font(.caption).foregroundStyle(.secondary)
        }
        Text("声音克隆使用 Qwen3-TTS 1.7B Base BF16 模型。")
            .font(.caption).foregroundStyle(.secondary)
        #endif
        #if (os(macOS) && canImport(KernStrideTTS)) || (os(iOS) && !targetEnvironment(simulator))
        Button("声音设计（BF16）…") { showingVoiceDesign = true }
            .disabled(referenceAudio.phase != .idle)
            .sheet(isPresented: $showingVoiceDesign) {
                VoiceDesignSettings(referenceAudio: referenceAudio)
            }
        #endif
    }
    #endif

    private var speakerPicker: some View {
        Picker("Speaker", selection: $speaker) {
            Text("Automatic").tag("auto")
            ForEach(["vivian", "serena", "uncle_fu", "ryan", "aiden", "ono_anna", "sohee", "eric", "dylan"], id: \.self) {
                Text($0).tag($0)
            }
        }
    }
}
