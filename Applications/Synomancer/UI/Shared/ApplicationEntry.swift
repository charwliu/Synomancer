//
//  ApplicationEntry 2.swift
//  Synomancer
//
//  Created by Wei LIU on 1/31/25.
//


//
//  ApplicationEntry.swift
//  Enchanted
//
//  Created by Augustinas Malinauskas on 12/02/2024.
//
import SwiftUI
import SwiftData

struct ApplicationEntry: View {
    var chatDetailOnly = false
    var readBookContext: (@MainActor @Sendable (ReaderChatContext.Scope) throws -> ReaderChatContext)? = nil
    var bookDetails: ReaderAISource? = nil
    @AppStorage("colorScheme") private var colorScheme: AppColorScheme = .system
    @AppStorage(AutomaticResponseSpeech.enabledKey) private var automaticReadAloud = false
    @State private var languageModelStore = LanguageModelStore.shared
    @State private var conversationStore = ConversationStore.shared
    @State private var completionsStore = CompletionsStore.shared
    @State private var appStore = AppStore.shared
    
    var body: some View {
        VStack {
            if !chatDetailOnly && appStore.appState == .voice {
                Voice(languageModelStore: languageModelStore, conversationStore: conversationStore, appStore: appStore)
            } else {
                Chat(languageModelStore: languageModelStore, conversationStore: conversationStore,
                     appStore: appStore, detailOnly: chatDetailOnly, readBookContext: readBookContext, bookDetails: bookDetails)
            }
        }
        .task {
            if conversationStore.automaticSpeech == nil {
                conversationStore.automaticSpeech = AutomaticResponseSpeech(preferences: .standard,
                    speak: { await SpeechSynthesizer.shared.speak(text: $0, automatically: true) },
                    stop: { SpeechSynthesizer.shared.stopAutomaticSpeech() })
            }
            
            if let bundleIdentifier = Bundle.main.bundleIdentifier {
                print("Bundle Identifier: \(bundleIdentifier)")
            } else {
                print("Bundle Identifier not found.")
            }
            
            completionsStore.load()
            Task {
                async let loadModels: () = languageModelStore.loadModels()
                async let loadConversations: () = conversationStore.loadConversations()
                
                do {
                    _ = try await loadModels
                    _ = try await loadConversations
                } catch {
                    AppStore.shared.uiLog(message: error.localizedDescription, status: .error)
                }
            }
        }
        .preferredColorScheme(colorScheme.toiOSFormat)
        .onChange(of: automaticReadAloud) { _, enabled in
            if !enabled { conversationStore.automaticSpeech?.cancel() }
        }
    }
}
