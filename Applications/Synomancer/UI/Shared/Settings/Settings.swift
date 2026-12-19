//
//  Settings.swift
//  Synomancer
//
//  Created by Wei LIU on 1/31/25.
//


import SwiftUI
import Combine

struct Settings: View {
    var languageModelStore = LanguageModelStore.shared
    var conversationStore = ConversationStore.shared

    @AppStorage("systemPrompt") private var systemPrompt: String = ""
    @AppStorage("vibrations") private var vibrations: Bool = true
    @AppStorage("colorScheme") private var colorScheme = AppColorScheme.system
    @AppStorage("defaultMLXModel") private var defaultMLXModel: String = ""
    @AppStorage("appUserInitials") private var appUserInitials: String = ""
    @AppStorage("voiceIdentifier") private var voiceIdentifier: String = ""

    @StateObject private var speechSynthesiser = SpeechSynthesizer.shared

    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    @State private var cancellable: AnyCancellable?
    @State private var openAISettings = OpenAISettingsState()

    private func refreshModels() {
        Task {
            do { try await languageModelStore.loadModels() }
            catch { AppStore.shared.uiLog(message: error.localizedDescription, status: .error) }
        }
    }

    private func applyPendingOpenAIChanges() {
        var changed = false
        for service in openAISettings.services {
            do {
                if try openAISettings.applyChanges(to: service.id) { changed = true }
            } catch {
                AppStore.shared.uiLog(message: error.localizedDescription, status: .error)
            }
        }
        if changed { refreshModels() }
    }

    private func deleteAll() {
        Task {
            conversationStore.deleteAllConversations()
            try? await languageModelStore.deleteAllModels()
        }
    }

    var body: some View {
        SettingsView(
            systemPrompt: $systemPrompt,
            vibrations: $vibrations,
            colorScheme: $colorScheme,
            defaultModel: $defaultMLXModel,
            appUserInitials: $appUserInitials,
            voiceIdentifier: $voiceIdentifier,
            openAISettings: openAISettings,
            refreshModels: refreshModels,
            deleteAll: deleteAll,
            localModels: languageModelStore.models,
            voices: speechSynthesiser.voices
        )
        #if os(macOS)
        .frame(width: 760, height: 620)
        .background(SettingsWindowControls(title: String(appLocalized: "Settings"),
                                           onClose: applyPendingOpenAIChanges))
        #else
        .frame(maxWidth: 700)
        #endif
        .task {
            openAISettings.load()
        }
        #if os(visionOS)
        .frame(minWidth: 600, minHeight: 800)
        #endif
        .onChange(of: defaultMLXModel) { _, modelName in
            languageModelStore.setModel(modelName: modelName)
        }
        .onAppear {
            /// refresh voices in the background
            cancellable = timer.sink { _ in
                speechSynthesiser.fetchVoices()
            }
        }
        .onDisappear {
            #if !os(macOS)
            applyPendingOpenAIChanges()
            #endif
            cancellable?.cancel()
        }
    }
}

#if os(macOS)
private struct SettingsWindowControls: NSViewRepresentable {
    let title: String
    let onClose: () -> Void

    func makeNSView(context: Context) -> WindowObserver {
        let view = WindowObserver()
        view.onClose = onClose
        view.title = title
        return view
    }

    func updateNSView(_ view: WindowObserver, context: Context) {
        view.onClose = onClose
        view.title = title
    }

    final class WindowObserver: NSView {
        var onClose: (() -> Void)?
        var title = "" {
            didSet { window?.title = title }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            guard let window else { return }
            window.title = title
            window.styleMask.subtract([.miniaturizable, .resizable])
            window.standardWindowButton(.miniaturizeButton)?.isEnabled = false
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                                   name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func windowWillClose(_ notification: Notification) { onClose?() }
    }
}
#endif

#Preview {
    Settings()
}
