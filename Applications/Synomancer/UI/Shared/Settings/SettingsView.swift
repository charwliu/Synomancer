//
//  SettingsView.swift
//  Synomancer
//
//  Created by Wei LIU on 1/31/25.
//


import SwiftUI
import AVFoundation

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var systemPrompt: String
    @Binding var vibrations: Bool
    @Binding var colorScheme: AppColorScheme
    @Binding var defaultModel: String
    @Binding var appUserInitials: String
    @Binding var voiceIdentifier: String
    var openAISettings: OpenAISettingsState
    var refreshModels: () -> ()
    var deleteAll: () -> ()
    var localModels: [LanguageModelSD]
    var voices: [AVSpeechSynthesisVoice]
    
    #if os(macOS)
    @AppStorage(LocalChatPreferences.enabledKey) private var mtpEnabled = LocalChatPreferences.defaultMTP
    @AppStorage(LocalChatPreferences.temperatureKey) private var localTemperature = LocalChatPreferences.defaultTemperature
    @AppStorage(LocalChatOutputLimit.key) private var localChatOutputLimit = LocalChatOutputLimit.defaultValue
    #endif
    @AppStorage("appleIntelligenceEffectEnabled") private var intelligenceEffectEnabled = true
    private let interfaceLanguage = AppInterfaceLanguageSettings.shared
    @State private var deleteConversationsDialog = false
    
    @State private var modelList: OpenAIModelList?
    @State private var selectedTab = SettingsTab.general
    #if os(iOS)
    @State private var editingVoice: VoiceCloneReference.SavedVoice?
    #endif

    private enum SettingsTab: Hashable {
        case general, library, models, speech, localAPI, credentials
    }

    var body: some View {
        VStack(spacing: 0) {
            #if !os(macOS)
            Text("Settings").font(.headline)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .trailing) {
                    Button("Done") { dismiss() }
                }
                .padding()
            #endif

            TabView(selection: $selectedTab) {
                generalSettings
                    .tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
                Form {
                    ReaderCloudSettingsView()
                    ReaderNoteConnectionSettings(account: ReaderCloudController.shared.libraryRevision)
                        .id(ReaderCloudController.shared.libraryRevision)
                    #if os(macOS)
                    BookTeXSettings()
                    #endif
                }
                    .formStyle(.grouped)
                    .tabItem { Label("Library", systemImage: "books.vertical") }.tag(SettingsTab.library)
                CredentialRecoverySettings()
                    .tabItem { Label("Credentials", systemImage: "key.horizontal") }.tag(SettingsTab.credentials)
                modelSettings
                    .tabItem { Label("Models", systemImage: "cpu") }.tag(SettingsTab.models)
                speechSettings
                    .tabItem { Label("Speech", systemImage: "waveform") }.tag(SettingsTab.speech)
                Form { LocalChatAPISettings() }
                    .formStyle(.grouped)
                    .tabItem { Label("Local API", systemImage: "server.rack") }.tag(SettingsTab.localAPI)
            }
        }
        .preferredColorScheme(colorScheme.toiOSFormat)
        #if os(iOS)
        .fullScreenCover(item: $editingVoice) { voice in
            SavedVoiceEditor(voice: voice)
        }
        #endif
        .confirmationDialog("Delete All Conversations?", isPresented: $deleteConversationsDialog) {
            Button("Delete", role: .destructive) { deleteAll() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Delete All Conversations?")
        }
    }

    private var generalSettings: some View {
        Form {
            Section("Appearance") {
                Picker("Appearance", selection: $colorScheme) {
                    ForEach(AppColorScheme.allCases, id: \.self) { scheme in
                        Text(scheme.toString).tag(scheme)
                    }
                }
                Toggle("生成时显示彩色流光", isOn: $intelligenceEffectEnabled)
                Text("聊天生成和图像处理时，在内容边缘显示流光。遵循系统减少动态效果设置。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("App") {
                Picker("Interface Language", selection: Binding(
                    get: { interfaceLanguage.language }, set: interfaceLanguage.select
                )) {
                    ForEach(AppInterfaceLanguage.allCases, id: \.self) { language in
                        Text(verbatim: language.displayName).tag(language)
                    }
                }
                TextField("Initials", text: $appUserInitials).autocorrectionDisabled()
                #if os(iOS)
                Toggle("Vibrations", isOn: $vibrations)
                #endif
            }
            Section("Data") {
                Button("Clear All Data", role: .destructive) { deleteConversationsDialog = true }
            }
        }.formStyle(.grouped)
    }

    private var modelSettings: some View {
        Form {
            OpenAISettings(refreshModels: refreshModels, state: openAISettings, modelList: $modelList)
            #if os(macOS)
            HuggingFaceSettings(onDownloadComplete: refreshModels)
            Section("Chat Models") {
                Button("Refresh Models", action: refreshModels)
                Text("Models are loaded directly from HF_HOME on this device.")
                    .font(.caption).foregroundStyle(.secondary)
                if localModels.isEmpty {
                    Text("No chat model found. Choose HF_HOME or configure OpenAI.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Default Model", selection: $defaultModel) {
                        ForEach(localModels, id: \.self) { model in
                            Text(model.displayName).tag(model.name)
                        }
                    }
                }
                Picker("Local Chat Output Limit", selection: Binding(
                    get: { LocalChatOutputLimit.choices.contains(localChatOutputLimit) ? localChatOutputLimit : LocalChatOutputLimit.defaultValue },
                    set: { localChatOutputLimit = $0 }
                )) {
                    ForEach(LocalChatOutputLimit.choices, id: \.self) { limit in
                        Text("\(limit.formatted()) tokens").tag(limit)
                    }
                }
                Text("Applies to the next local chat response, including tokens used for thinking. The model’s context window can reduce the available output.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Use Local Qwen MTP", isOn: $mtpEnabled)
                HStack {
                    Text("Local Chat Temperature")
                    Slider(value: $localTemperature, in: 0...2, step: 0.1)
                    Text(localTemperature, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
                if !mtpEnabled || localTemperature != 0 {
                    Button("恢复默认设置（温度 0，开启 MTP）") {
                        localTemperature = LocalChatPreferences.defaultTemperature
                        mtpEnabled = LocalChatPreferences.defaultMTP
                    }
                }
                Text("MTP 需要温度为 0 且模型带有草稿权重。每条本地回答下方会显示实际状态和草稿接受数。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            #endif
            Section("System prompt") {
                TextEditor(text: $systemPrompt).font(.system(size: 13))
                    .frame(minHeight: 120).multilineTextAlignment(.leading)
            }
        }
        .formStyle(.grouped)
        // A Group inside a Form distributes its sheet modifier to the individual rows.
        .sheet(item: $modelList) { OpenAIModelListView(list: $0) }
    }

    private var speechSettings: some View {
        Form {
            LocalSpeechSettings()
            #if os(iOS)
            LocalTTSSettings(voiceIdentifier: $voiceIdentifier, voices: voices, openVoiceSettings: openVoiceSettings,
                             editVoice: { editingVoice = $0 })
            #else
            LocalTTSSettings(voiceIdentifier: $voiceIdentifier, voices: voices, openVoiceSettings: openVoiceSettings)
            #endif
        }.formStyle(.grouped)
    }

    private func openVoiceSettings() {
        #if os(macOS)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?SpeakableItems") {
            NSWorkspace.shared.open(url)
        }
        #else
        if let url = URL(string: "App-Prefs:root=General&path=ACCESSIBILITY"), UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
        #endif
    }
}

#Preview {
    SettingsView(
        systemPrompt: .constant("You are an intelligent assistant solving complex problems. You are an intelligent assistant solving complex problems. You are an intelligent assistant solving complex problems."),
        vibrations: .constant(true),
        colorScheme: .constant(.light),
        defaultModel: .constant("Synomancer/Qwen4-35B-A3B-oQ4e-mtp-bf16"),
        appUserInitials: .constant("AM"),
        voiceIdentifier: .constant("sample"),
        openAISettings: OpenAISettingsState(),
        refreshModels: {},
        deleteAll: {},
        localModels: LanguageModelSD.sample,
        voices: []
    )
}
