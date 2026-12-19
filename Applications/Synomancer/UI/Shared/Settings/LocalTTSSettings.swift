import SwiftUI
import AVFoundation

struct LocalTTSSettings: View {
    @Binding var voiceIdentifier: String
    let voices: [AVSpeechSynthesisVoice]
    let openVoiceSettings: () -> Void

    @AppStorage(SpeechEngine.preferenceKey) private var engine = SpeechEngine.native
    @AppStorage(KernStrideSpeechModel.preferenceKey) private var model = KernStrideSpeechModel.defaultSelection
    @AppStorage("localTTSSpeaker") private var speaker = "auto"
    @AppStorage("localTTSLanguage") private var language = "auto"
    @AppStorage(AutomaticResponseSpeech.enabledKey) private var automaticReadAloud = false

    private var usesQwen: Bool {
        #if os(macOS)
        engine == .kernStride && model == .qwen3TTS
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
                Text(verbatim: "Native").tag(SpeechEngine.native)
                Text(verbatim: "KernStride").tag(SpeechEngine.kernStride)
            }
            if engine == .kernStride {
                Picker("Speech Model", selection: $model) {
                    Text("System Voice").tag(KernStrideSpeechModel.system)
                    Text("KernStride · Qwen3-TTS 1.7B").tag(KernStrideSpeechModel.qwen3TTS)
                }
            }
            #endif
            if usesQwen {
                Picker("Language", selection: $language) {
                    Text("Automatic (Chinese / English)").tag("auto")
                    Text("Chinese").tag("chinese")
                    Text("English").tag("english")
                }
                Picker("Speaker", selection: $speaker) {
                    Text("Automatic").tag("auto")
                    ForEach(["vivian", "serena", "uncle_fu", "ryan", "aiden", "ono_anna", "sohee", "eric", "dylan"], id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Text("Uses CustomVoice model and speech-tokenizer weights from the shared HF_HOME cache. No automatic model download.")
                    .font(.caption).foregroundStyle(.secondary)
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
    }
}
