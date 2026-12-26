import SwiftUI
import AVFoundation
#if os(macOS) || os(iOS)
import UniformTypeIdentifiers
#endif

struct LocalTTSSettings: View {
    @Binding var voiceIdentifier: String
    let voices: [AVSpeechSynthesisVoice]
    let openVoiceSettings: () -> Void
    #if os(iOS)
    let editVoice: (VoiceCloneReference.SavedVoice) -> Void
    #endif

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
    #if os(macOS)
    @State private var editingVoice: VoiceCloneReference.SavedVoice?
    #endif
    @State private var deletingVoice: VoiceCloneReference.SavedVoice?
    @State private var isImporting = false
    @State private var importError: String?
    @StateObject private var referenceAudio = VoiceCloneAudioControls()
    @AppStorage(VoiceCloneReference.audioLanguageKey) private var referenceLanguage = VoiceCloneReference.ReferenceLanguage.chinese
    @State private var recordingScripts: [VoiceCloneReference.ReferenceLanguage: String] = [:]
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
        #if os(macOS)
        .sheet(item: $editingVoice) { voice in
            SavedVoiceEditor(voice: voice)
        }
        #endif
        #if os(macOS) || os(iOS)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.audio]) { result in
            do {
                try VoiceCloneReference.saveAudio(result.get(), language: referenceLanguage)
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
            if VoiceCloneReference.builtIn() != nil {
                Text("内置音色").tag(KernStrideVoiceSelection.builtIn)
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
        case .builtIn:
            let chinese = VoiceCloneReference.builtInReference(for: .chinese)
            let english = VoiceCloneReference.builtInReference(for: .english)
            if let chinese { referenceDetails(chinese, language: .chinese) }
            if let english { referenceDetails(english, language: .english) }
        case .custom:
            customReferenceSettings
        case .saved(let id):
            if let voice = savedVoices.first(where: { $0.id == id }) {
                if let chinese = voice.chinese { referenceDetails(chinese.reference, language: .chinese) }
                if let english = voice.english { referenceDetails(english.reference, language: .english) }
                Button("编辑音色…") {
                    referenceAudio.stopPreview()
                    #if os(iOS)
                    editVoice(voice)
                    #else
                    editingVoice = voice
                    #endif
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

    private func referenceDetails(_ reference: VoiceCloneReference,
                                  language: VoiceCloneReference.ReferenceLanguage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(language.title)
                Spacer()
                previewReference(reference, language: language)
                    .accessibilityIdentifier("voice-clone-preview-\(language.rawValue)")
            }
            if let transcript = reference.transcript {
                Text(verbatim: transcript)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        #if os(iOS)
        .buttonStyle(.borderless)
        #endif
    }

    private func previewReference(_ reference: VoiceCloneReference? = nil,
                                  language: VoiceCloneReference.ReferenceLanguage? = nil) -> some View {
        let playing = referenceAudio.isPreviewing && referenceAudio.previewLanguage == language
        return Button(playing ? "停止试听" : "试听参考音频") {
            if playing { referenceAudio.stopPreview() }
            else { referenceAudio.preview(reference: reference, language: language) }
        }
        .disabled(referenceAudio.phase != .idle)
    }

    @ViewBuilder private var customReferenceSettings: some View {
        let language = referenceLanguage
        let script = Binding(
            get: { recordingScripts[language] ?? language.recordingScript },
            set: { recordingScripts[language] = $0 }
        )
        LabeledContent("参考音频", value: referenceName.isEmpty ? String(localized: "未选择") : referenceName)
        HStack {
            Button("选择参考音频…") { isImporting = true }
                .disabled(referenceAudio.phase != .idle)
            if referenceBookmark != nil { previewReference() }
        }
        #if os(iOS)
        .buttonStyle(.borderless)
        #endif
        Picker("参考音频语言", selection: $referenceLanguage) {
            Text("Chinese").tag(VoiceCloneAudioControls.Language.chinese)
            Text("English").tag(VoiceCloneAudioControls.Language.english)
        }
        .disabled(referenceAudio.phase != .idle)
        TextField("照读文字（可选）", text: script, axis: .vertical)
            .multilineTextAlignment(.leading)
            .lineLimit(2...5)
            .disabled(referenceAudio.phase != .idle)
        HStack {
            switch referenceAudio.phase {
            case .recording:
                Button("停止录制并保存") { referenceAudio.finishRecording() }
                Button("取消录制", role: .cancel) { referenceAudio.cancel() }
            case .preparing, .transcribing:
                ProgressView().controlSize(.small)
                Text(referenceAudio.phase == .preparing ? "准备录制…" : "正在生成逐字稿…")
                Button("取消", role: .cancel) { referenceAudio.cancel() }
            case .idle:
                Button("录制参考音频") {
                    referenceAudio.startRecording(language: language, transcript: script.wrappedValue)
                }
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
struct SavedVoiceEditor: View {
    let voice: VoiceCloneReference.SavedVoice
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var chinese: VoiceCloneReference.ReferenceEdit
    @State private var english: VoiceCloneReference.ReferenceEdit
    @State private var importLanguage: VoiceCloneReference.ReferenceLanguage?
    @State private var recordingLanguage: VoiceCloneReference.ReferenceLanguage?
    @State private var isImporting = false
    @State private var errorMessage: String?

    init(voice: VoiceCloneReference.SavedVoice) {
        self.voice = voice
        _name = State(initialValue: voice.name)
        _chinese = State(initialValue: .init(voice.chinese))
        _english = State(initialValue: .init(voice.english))
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("音色名称", text: $name)
                referenceFields(.chinese, edit: $chinese)
                referenceFields(.english, edit: $english)
                if !chinese.hasAudio && !english.hasAudio {
                    Text("请至少添加一组参考音频。").foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("编辑音色")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                  (!chinese.hasAudio && !english.hasAudio))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 490)
        #endif
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.audio]) { result in
            guard let language = importLanguage else { return }
            importLanguage = nil
            do {
                let replacement = try VoiceCloneReference.ReplacementAudio(result.get())
                let input = edit(for: language)
                input.wrappedValue.audio = .replace(replacement)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .sheet(item: $recordingLanguage) { language in
            ReferenceRecordingSheet(language: language) { url, transcript in
                let replacement = try VoiceCloneReference.ReplacementAudio(url)
                edit(for: language).wrappedValue = .init(replacement: replacement, transcript: transcript ?? "")
            }
        }
        .alert("编辑音色", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: errorMessage ?? "")
        }
    }

    private func referenceFields(_ language: VoiceCloneReference.ReferenceLanguage,
                                 edit: Binding<VoiceCloneReference.ReferenceEdit>) -> some View {
        Section {
            if case .replace(let replacement) = edit.wrappedValue.audio {
                LabeledContent("参考音频", value: replacement.name)
            }
            if edit.wrappedValue.hasAudio {
                TextField("参考音频逐字稿", text: edit.transcript, axis: .vertical)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3...6)
            }
            Button(edit.wrappedValue.hasAudio ? "替换参考音频…" : "添加参考音频…") {
                importLanguage = language
                isImporting = true
            }
            Button("录制参考音频…") { recordingLanguage = language }
            if edit.wrappedValue.hasAudio {
                Button("移除此参考", role: .destructive) { edit.wrappedValue = .init(nil) }
            }
        } header: {
            Text(language.title)
        }
    }

    private func edit(for language: VoiceCloneReference.ReferenceLanguage) -> Binding<VoiceCloneReference.ReferenceEdit> {
        language == .chinese ? $chinese : $english
    }

    private func save() {
        do {
            _ = try VoiceCloneReference.updateVoice(id: voice.id, name: name, chinese: chinese, english: english)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct ReferenceRecordingSheet: View {
    let language: VoiceCloneReference.ReferenceLanguage
    let save: VoiceCloneAudioControls.SaveRecording
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var recorder = VoiceCloneAudioControls()
    @State private var script: String
    @State private var hasRecording = false

    init(language: VoiceCloneReference.ReferenceLanguage, save: @escaping VoiceCloneAudioControls.SaveRecording) {
        self.language = language
        self.save = save
        _script = State(initialValue: language.recordingScript)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("照读文字（可选）", text: $script, axis: .vertical)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3...6)
                    .disabled(recorder.phase != .idle)
                switch recorder.phase {
                case .idle:
                    Button("录制参考音频") {
                        recorder.startRecording(language: language, transcript: script) { url, transcript in
                            try save(url, transcript)
                            hasRecording = true
                        }
                    }
                case .recording:
                    Button("停止录制并保存") { recorder.finishRecording() }
                    Button("取消录制", role: .cancel) { recorder.cancel() }
                case .preparing, .transcribing:
                    ProgressView(recorder.phase == .preparing ? "准备录制…" : "正在生成逐字稿…")
                    Button("取消", role: .cancel) { recorder.cancel() }
                }
                if let message = recorder.errorMessage {
                    Text(verbatim: message).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(Text(language.title))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(hasRecording ? "完成" : "关闭") { dismiss() }
                        .disabled(recorder.phase == .transcribing)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 260)
        #endif
        .interactiveDismissDisabled(recorder.phase == .transcribing)
        .onDisappear { recorder.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { recorder.cancel() }
        }
    }
}
#endif
