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
    @AppStorage(KernStrideVoiceSelection.preferenceKey) private var voiceIdentifierPreference: String?
    @AppStorage("localTTSLanguage") private var language = "auto"
    @AppStorage(AutomaticResponseSpeech.enabledKey) private var automaticReadAloud = false
    #if os(macOS) || os(iOS)
    @AppStorage(VoiceCloneReference.audioBookmarkKey) private var referenceBookmark: Data?
    @AppStorage(VoiceCloneReference.audioNameKey) private var referenceName = ""
    @AppStorage(VoiceCloneReference.transcriptKey) private var referenceTranscript = ""
    @AppStorage(VoiceCloneReference.savedVoicesKey) private var savedVoiceData: Data?
    @State private var customVoiceName = ""
    @State private var editingVoice: VoiceCloneReference.SavedVoice?
    @State private var deletingVoice: VoiceCloneReference.SavedVoice?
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
    #endif

    private var usesKernStride: Bool {
        #if os(macOS)
        engine == .kernStride
        #elseif os(iOS) && !targetEnvironment(simulator)
        UIDevice.current.userInterfaceIdiom == .pad && engine == .localQwen
        #else
        false
        #endif
    }

    private var selectedVoice: KernStrideVoiceSelection {
        let voice = voiceIdentifierPreference.flatMap(KernStrideVoiceSelection.init(identifier:))
            ?? KernStrideVoiceSelection.selection(in: .standard)
        #if os(iOS)
        if voice == .system { return .speaker("auto") }
        #endif
        return voice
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
            #elseif os(iOS) && !targetEnvironment(simulator)
            if UIDevice.current.userInterfaceIdiom == .pad {
                Picker("Reading Engine", selection: $engine) {
                    Text(verbatim: "Native").tag(SpeechEngine.native)
                    Text(verbatim: "KernStride").tag(SpeechEngine.localQwen)
                }
            }
            #endif
            #if os(macOS) || os(iOS)
            if usesKernStride { kernStrideVoicePicker }
            #endif
            if usesKernStride && selectedVoice.model != .system {
                Picker("Language", selection: $language) {
                    Text("Automatic (Chinese / English)").tag("auto")
                    Text("Chinese").tag("chinese")
                    Text("English").tag("english")
                }
                #if os(macOS) || os(iOS)
                if selectedVoice.model == .qwen3TTSClone {
                    cloneSettings
                        .onDisappear { referenceAudio.cancel() }
                        .onChange(of: scenePhase) { _, phase in
                            if phase == .background { referenceAudio.cancel() }
                        }
                        .onChange(of: referenceBookmark) { _, _ in referenceAudio.stopPreview() }
                        .onChange(of: selectedVoice) { _, _ in referenceAudio.cancel() }
                } else {
                    #if os(iOS)
                    Picker("Inference precision", selection: $precision) {
                        Text(verbatim: "INT8").tag(8)
                        Text(verbatim: "BF16").tag(16)
                    }
                    Text("INT8 uses prequantized model.int8.safetensors. BF16 uses model.safetensors.")
                        .font(.caption).foregroundStyle(.secondary)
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
        .sheet(item: $editingVoice) { voice in
            SavedVoiceEditor(voice: voice)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.audio]) { result in
            do {
                try VoiceCloneReference.saveAudio(result.get())
            } catch { importError = error.localizedDescription }
        }
        .alert("Qwen3-TTS", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: { Text(importError ?? "") }
        #endif
    }

    #if os(macOS) || os(iOS)
    private var savedVoices: [VoiceCloneReference.SavedVoice] {
        VoiceCloneReference.SavedVoice.decode(savedVoiceData)
    }

    private var kernStrideVoicePicker: some View {
        let selection = Binding(get: { selectedVoice }, set: { voiceIdentifierPreference = $0.identifier })
        return Picker("音色", selection: selection) {
            #if os(macOS)
            Text("System Voice").tag(KernStrideVoiceSelection.system)
            #endif
            Section("预设音色") {
                ForEach(KernStrideVoiceSelection.speakers, id: \.self) { speaker in
                    if speaker == "auto" {
                        Text("Automatic").tag(KernStrideVoiceSelection.speaker(speaker))
                    } else {
                        Text(verbatim: speaker).tag(KernStrideVoiceSelection.speaker(speaker))
                    }
                }
            }
            Section("内置音色") {
                ForEach(VoiceCloneReference.BuiltInMode.allCases, id: \.self) { mode in
                    if VoiceCloneReference.builtIn(mode) != nil {
                        Text(mode.title).tag(KernStrideVoiceSelection.builtIn(mode))
                    }
                }
            }
            Section("自定义音色") {
                ForEach(savedVoices) { voice in
                    Text(verbatim: voice.name).tag(KernStrideVoiceSelection.saved(voice.id))
                }
                Text("自定义").tag(KernStrideVoiceSelection.custom)
            }
        }
        .disabled(referenceAudio.phase != .idle)
    }

    @ViewBuilder private var cloneSettings: some View {
        switch selectedVoice {
        case .builtIn(let mode):
            if let reference = VoiceCloneReference.builtIn(mode) {
                previewReference
                if let transcript = reference.transcript {
                    referenceTranscriptLabel(transcript)
                }
            }
        case .custom:
            customReferenceSettings
        case .saved(let id):
            if let voice = savedVoices.first(where: { $0.id == id }) {
                previewReference
                if let transcript = voice.transcript {
                    referenceTranscriptLabel(transcript)
                }
                Button("编辑音色…") {
                    referenceAudio.stopPreview()
                    editingVoice = voice
                }
                Button("删除音色…", role: .destructive) { deletingVoice = voice }
                    .alert("删除自定义音色？",
                           isPresented: Binding(get: { deletingVoice != nil }, set: { if !$0 { deletingVoice = nil } }),
                           presenting: deletingVoice) { voice in
                        Button("删除", role: .destructive) { deleteSavedVoice(voice) }
                        Button("Cancel", role: .cancel) {}
                    } message: { voice in
                        Text("将从音色列表中移除「\(voice.name)」。参考音频文件会保留。")
                    }
            }
        default:
            EmptyView()
        }
        if let message = referenceAudio.errorMessage {
            Text(verbatim: message).font(.caption).foregroundStyle(.red)
        }
    }

    private func referenceTranscriptLabel(_ transcript: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("参考音频逐字稿")
            Text(verbatim: transcript)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var previewReference: some View {
        Button(referenceAudio.isPreviewing ? "停止试听" : "试听参考音频") {
            if referenceAudio.isPreviewing { referenceAudio.stopPreview() }
            else { referenceAudio.preview() }
        }
        .disabled(referenceAudio.phase != .idle)
    }

    @ViewBuilder private var customReferenceSettings: some View {
        LabeledContent("参考音频", value: referenceName.isEmpty ? String(localized: "未选择") : referenceName)
        HStack {
            Button("选择参考音频…") { isImporting = true }
                .disabled(referenceAudio.phase != .idle)
            if referenceBookmark != nil { previewReference }
        }
        #if os(iOS)
        .buttonStyle(.borderless)
        #endif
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
        #if os(iOS)
        .buttonStyle(.borderless)
        #endif
        #if (os(macOS) && canImport(KernStrideTTS)) || (os(iOS) && !targetEnvironment(simulator))
        Button("设计参考音频（BF16）…") { showingVoiceDesign = true }
            .disabled(referenceAudio.phase != .idle)
            .sheet(isPresented: $showingVoiceDesign) {
                VoiceDesignSettings(referenceAudio: referenceAudio)
            }
        #endif
        if referenceBookmark != nil {
            TextField("参考音频逐字稿", text: $referenceTranscript, axis: .vertical)
                .multilineTextAlignment(.leading)
                .lineLimit(3...6)
                .disabled(referenceAudio.phase != .idle)
        }
        TextField("音色名称", text: $customVoiceName)
            .disabled(referenceAudio.phase != .idle)
        Button("保存音色", action: saveCustomVoice)
            .disabled(referenceAudio.phase != .idle || referenceBookmark == nil ||
                      customVoiceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func deleteSavedVoice(_ voice: VoiceCloneReference.SavedVoice) {
        referenceAudio.stopPreview()
        do {
            try VoiceCloneReference.deleteVoice(id: voice.id)
        } catch {
            importError = error.localizedDescription
        }
    }

    private func saveCustomVoice() {
        do {
            let voice = try VoiceCloneReference.saveVoice(named: customVoiceName)
            voiceIdentifierPreference = KernStrideVoiceSelection.saved(voice.id).identifier
            customVoiceName = ""
        } catch {
            importError = error.localizedDescription
        }
    }
    #endif
}

#if os(macOS) || os(iOS)
private struct SavedVoiceEditor: View {
    let voice: VoiceCloneReference.SavedVoice
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var transcript: String
    @State private var replacement: VoiceCloneReference.ReplacementAudio?
    @State private var isImporting = false
    @State private var errorMessage: String?

    init(voice: VoiceCloneReference.SavedVoice) {
        self.voice = voice
        _name = State(initialValue: voice.name)
        _transcript = State(initialValue: voice.transcript ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("音色名称", text: $name)
                TextField("参考音频逐字稿", text: $transcript, axis: .vertical)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3...6)
                if let replacement {
                    LabeledContent("参考音频", value: replacement.name)
                }
                Button("替换参考音频…") { isImporting = true }
            }
            .formStyle(.grouped)
            .navigationTitle("编辑音色")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 260)
        #endif
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.audio]) { result in
            do {
                replacement = try VoiceCloneReference.ReplacementAudio(result.get())
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .alert("编辑音色", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
    }

    private func save() {
        do {
            _ = try VoiceCloneReference.updateVoice(id: voice.id, name: name, transcript: transcript, replacement: replacement)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
#endif
