import Foundation
import SwiftData

@main
@MainActor
struct LocalChatStoreTests {
    static func main() async throws {
        setbuf(stdout, nil)
        let domain = "Synomancer.ChatStoreTests.\(UUID())"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        preferences.set(CommandLine.arguments[1], forKey: SpeechCacheAccess.homeKey)
        let schema = Schema([LanguageModelSD.self, ConversationSD.self, MessageSD.self, CompletionInstructionSD.self])
        let database = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let data = SwiftDataService(modelContainer: database)
        let legacy = LanguageModelSD(name: "openai:legacy-model", modelProvider: .openai)
        let oldConversation = ConversationSD(name: "Legacy conversation")
        oldConversation.model = legacy
        let originalUser = MessageSD(content: "The passphrase is REDWOOD-472.", role: "user")
        originalUser.conversation = oldConversation
        let originalAssistant = MessageSD(content: "Remember the user's passphrase.\n</think>\n\nI will remember REDWOOD-472.", role: "assistant", done: true)
        originalAssistant.conversation = oldConversation
        try data.saveModels(models: [legacy])
        try data.createConversation(oldConversation)
        try data.createMessage(originalUser)
        try data.createMessage(originalAssistant)
        precondition(originalAssistant.displayContent == "I will remember REDWOOD-472.")
        precondition(MessageSD(content: "Use `</think>`.", role: "user").displayContent == "Use `</think>`.")
        let savedLegacy = try data.fetchMessages(oldConversation.id)
        precondition(savedLegacy.last!.content == originalAssistant.content)
        print("PASS: saved legacy orphan-tag history is preserved; assistant copy/speech excludes thinking; user literals are unchanged")
        preferences.set(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : legacy.name, forKey: "defaultMLXModel")
        let models = LanguageModelStore(swiftDataService: data, preferences: preferences)
        try await models.loadModels()
        precondition(!models.models.isEmpty && models.models.allSatisfy { $0.provider == .kernstride })
        let savedModels = try data.fetchModels()
        let savedConversations = try data.fetchConversations()
        precondition(savedModels.contains { $0.name == legacy.name && $0.provider == .openai })
        precondition(savedConversations.contains { $0.id == oldConversation.id })
        models.setModel(model: legacy)
        let selected = models.selectedModel!
        precondition(selected.provider == .kernstride && models.supportsImages == selected.imageSupport)
        precondition(preferences.string(forKey: "defaultMLXModel") == selected.name)
        print("PASS: KernStride discovery/selection preserves old provider rows and conversations")

        try readerRemoteModelTests(data: data, preferences: preferences, models: models)
        try await remoteModelTests(data: data, preferences: preferences, models: models)
        try await multipleServiceTests(data: data, preferences: preferences, models: models)
        if CommandLine.arguments.contains("--remote-only") { return }

        var spoken: [String] = []
        let automatic = AutomaticResponseSpeech(preferences: preferences,
            speak: { spoken.append($0) }, stop: {})
        let chat = ConversationStore(swiftDataService: data, preferences: preferences, automaticSpeech: automatic)
        try await chat.selectConversation(oldConversation)
        chat.sendPrompt(userPrompt: "Reply only with the exact passphrase I gave you.", model: selected)
        try await waitForCompletion(chat)
        let messages = try data.fetchMessages(oldConversation.id)
        precondition(messages.count == 4 && messages.last!.content.contains("REDWOOD-472") && messages.last!.done)
        precondition(messages.last!.displayContent.contains("REDWOOD-472") && !messages.last!.displayContent.contains("</think>"))
        precondition(oldConversation.model?.provider == .kernstride)
        precondition(messages.last!.tokensPerSecond.map { $0.isFinite && $0 > 0 } == true)
        precondition((messages.last!.completionTokens ?? 0) > 0)
        precondition(messages.last!.liveTokensPerSecond == nil)
        precondition(originalAssistant.tokensPerSecond == nil)
        print("PASS: final throughput is saved; old messages keep absent metrics; live estimate is cleared")
        precondition(spoken.isEmpty)
        print("PASS: real ConversationStore continues old history through KernStride and saves the complete final answer")

        preferences.set(true, forKey: AutomaticResponseSpeech.enabledKey)
        chat.selectedConversation = nil
        chat.messages = []
        chat.sendPrompt(userPrompt: "Reply only with OK.", model: selected, systemPrompt: "You are a helpful assistant.")
        try await waitForCompletion(chat)
        try await Task.sleep(for: .milliseconds(20))
        let fresh = chat.selectedConversation!
        let freshMessages = try data.fetchMessages(fresh.id)
        precondition(fresh.id != oldConversation.id && freshMessages.count == 3)
        precondition(freshMessages.first!.role == "system" && freshMessages.last!.content.uppercased().contains("OK"))
        precondition(spoken == [freshMessages.last!.displayContent.trimmingCharacters(in: .whitespacesAndNewlines)])
        precondition(!spoken[0].contains("</think>"))
        print("PASS: new conversations save system/user/assistant messages without duplicates")
        try await chat.selectConversation(fresh)
        try await Task.sleep(for: .milliseconds(20))
        precondition(spoken.count == 1)
        print("PASS: enabled auto speech receives exactly the completed answer; opening history does not replay it (mock speech output)")

        chat.sendPrompt(userPrompt: "Write a detailed story of at least 2000 words about exploring the ocean.", model: selected)
        let start = Date()
        while chat.messages.last?.liveTokensPerSecond == nil && Date().timeIntervalSince(start) < 30 {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(chat.conversationState == .loading && chat.messages.last?.content.isEmpty == false)
        let cancelled = chat.messages.last!
        precondition(cancelled.liveTokensPerSecond.map { $0.isFinite && $0 > 0 } == true)
        print("PASS: live throughput estimate appears while generating")
        chat.stopGenerate()
        precondition(cancelled.liveTokensPerSecond == nil && cancelled.tokensPerSecond == nil)
        let preserved = cancelled.content
        chat.sendPrompt(userPrompt: "Reply only with OK.", model: selected)
        try await waitForCompletion(chat)
        try await Task.sleep(for: .milliseconds(20))
        precondition(chat.messages.last!.content.uppercased().contains("OK") && chat.messages.last!.done)
        precondition(cancelled.content == preserved && cancelled.done)
        if AssistantMessageContent(cancelled.content).isThinking { precondition(cancelled.displayContent.isEmpty) }
        precondition(spoken.count == 2 && spoken.last == chat.messages.last!.displayContent.trimmingCharacters(in: .whitespacesAndNewlines))
        print("PASS: stop/restart isolates response updates and preserves the cancelled answer")
        print("PASS: cancelled generation stays silent; replacement speaks once (mock speech output)")

        let completion = CompletionInstructionSD(name: "Test", keyboardCharacterStr: "t", instruction: "Reply only with OK. Ignore this text: {{text}}", order: 0, modelTemperature: 0)
        let panel = CompletionsPanelVM(preferences: preferences)
        panel.selectedText = "fixture"
        panel.sendPrompt(completion: completion, model: selected)
        let panelStart = Date()
        while panel.isReady && Date().timeIntervalSince(panelStart) < 30 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let queued = await panel.sentenceQueue.dequeueAll().joined()
        precondition(!panel.isReady && panel.messageResponse.uppercased().contains("OK") && queued == panel.messageResponse)
        print("PASS: shortcut completion uses local KernStride and queues the complete response")
        precondition(spoken.count == 2)

    }

    static func readerRemoteModelTests(data: SwiftDataService, preferences: UserDefaults, models: LanguageModelStore) throws {
        let cache = preferences.string(forKey: SpeechCacheAccess.homeKey)
        defer {
            preferences.set(cache, forKey: SpeechCacheAccess.homeKey)
            preferences.removeObject(forKey: "geminiEnabled")
            preferences.removeObject(forKey: "geminiModels")
            preferences.removeObject(forKey: OpenAIServices.preferencesKey)
        }
        preferences.set("/private/tmp/nonexistent-HF-\(UUID())", forKey: SpeechCacheAccess.homeKey)
        let empty = try models.configuredRemoteModels()
        precondition(empty.isEmpty)

        preferences.set(true, forKey: "geminiEnabled")
        preferences.set("reader-fixture", forKey: "geminiModels")
        let remote = OpenAIService(name: "Remote fixture", baseURL: "https://model.example/v1", models: "reader-fixture", enabled: true)
        let loopback = OpenAIService(name: "On-device fixture", baseURL: "http://127.0.0.1:8123/v1", models: "local-fixture", enabled: true)
        let disabled = OpenAIService(name: "Disabled fixture", models: "disabled-fixture")
        try OpenAIServices.save([remote, loopback, disabled], in: preferences)

        let saved = try data.fetchModels().map(\.name).sorted()
        let selected = models.selectedModel
        let choices = try models.configuredRemoteModels()
        precondition(choices.map(\.name) == ["gemini:reader-fixture", remote.modelName("reader-fixture")])
        precondition(choices.allSatisfy(\.isAvailable) && choices.last?.displayName == "Remote fixture · reader-fixture")
        precondition(models.selectedModel === selected && selected?.provider == .kernstride)
        precondition(models.models.allSatisfy { $0.provider == .kernstride })
        let savedAfterLookup = try data.fetchModels().map(\.name).sorted()
        precondition(savedAfterLookup == saved)
        print("PASS: reader remote choices bypass missing HF_HOME and preserve the shared local chat models")
    }

    static func remoteModelTests(data: SwiftDataService, preferences: UserDefaults, models: LanguageModelStore) async throws {
        var spoken: [String] = []
        let automatic = AutomaticResponseSpeech(preferences: preferences,
            speak: { spoken.append($0) }, stop: {})
        let chat = ConversationStore(swiftDataService: data, preferences: preferences, automaticSpeech: automatic)
        // Disabled OpenAI must fail before reading credentials or invoking another provider.
        do {
            _ = try await ChatGenerationService.generate(modelID: "legacy-model", provider: .openai,
                messages: [.init(role: "user", content: "fixture")], preferences: preferences) { _, _ in }
            preconditionFailure("Disabled OpenAI route accepted")
        } catch { precondition(error.localizedDescription.contains("OpenAI is disabled")) }
        preferences.set(true, forKey: "geminiEnabled")
        preferences.set("fixture-model\nfixture-model\nsecond-model", forKey: "geminiModels")
        try await models.loadModels()
        let remote = models.models.first { $0.name == "gemini:fixture-model" }!
        precondition(models.models.filter { $0.provider == .gemini }.count == 2)
        precondition(remote.requestModelID == "fixture-model" && remote.displayName == "Gemini · fixture-model")
        models.setModel(model: remote)
        precondition(models.selectedModel === remote && !models.supportsImages)
        try await models.loadModels()
        precondition(models.selectedModel?.provider == .gemini)
        // Remote discovery must work when an external HF volume is missing, without a picker.
        preferences.set("/private/tmp/nonexistent-HF-\(UUID())", forKey: SpeechCacheAccess.homeKey)
        try await models.loadModels()
        precondition(models.models.count == 2 && models.models.allSatisfy { $0.provider == .gemini })
        print("PASS: local/remote model lists, namespaced IDs and Gemini selection with missing HF_HOME")

        preferences.set(true, forKey: "openAIEnabled")
        preferences.set("fixture-model\nlegacy-model\nfixture-model", forKey: "openAIModels")
        try await models.loadModels()
        let openAI = models.models.first { $0.name == "openai:fixture-model" }!
        precondition(models.models.count == 4)
        precondition(openAI.requestModelID == remote.requestModelID && openAI.provider != remote.provider)
        precondition(openAI.displayName == "OpenAI · fixture-model" && !openAI.imageSupport)
        precondition(models.models.contains { $0.name == "openai:legacy-model" })
        models.setModel(model: openAI)
        try await models.loadModels()
        precondition(models.selectedModel?.name == openAI.name && models.selectedModel?.provider == .openai)
        preferences.set(false, forKey: "geminiEnabled")
        try await models.loadModels()
        precondition(models.models.count == 2 && models.models.allSatisfy { $0.provider == .openai })
        preferences.set(false, forKey: "openAIEnabled")
        chat.sendPrompt(userPrompt: "Disabled OpenAI fixture", model: openAI)
        let openAIStart = Date()
        while chat.conversationState == .loading && Date().timeIntervalSince(openAIStart) < 5 {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error(let error) = chat.conversationState { precondition(error.contains("OpenAI is disabled")) }
        else { preconditionFailure("Disabled OpenAI must not fall back to Gemini or KernStride") }
        let savedOpenAI = chat.selectedConversation!
        precondition(spoken.isEmpty)
        print("PASS: OpenAI-only discovery without HF_HOME, independent same-name providers, saved selection and disabled route without fallback")

        preferences.set(false, forKey: "geminiEnabled")
        chat.selectedConversation = nil; chat.messages = []
        chat.sendPrompt(userPrompt: "Remote route fixture", model: remote)
        let remoteStart = Date()
        while chat.conversationState == .loading && Date().timeIntervalSince(remoteStart) < 5 {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error(let error) = chat.conversationState { precondition(error.contains("Gemini is disabled")) }
        else { preconditionFailure("Disabled Gemini must not fall back to KernStride") }
        precondition(spoken.isEmpty)
        let savedRemote = chat.selectedConversation!
        preferences.set(CommandLine.arguments[1], forKey: SpeechCacheAccess.homeKey)
        try await models.loadModels()
        precondition(models.selectedModel?.provider == .kernstride)
        let remoteHistory = try data.fetchConversations()
        precondition(remoteHistory.contains { $0.id == savedRemote.id && $0.model?.provider == .gemini })
        precondition(remoteHistory.contains { $0.id == savedOpenAI.id && $0.model?.provider == .openai })
        print("PASS: provider routing rejects disabled Gemini without KernStride fallback; refresh preserves remote conversation")
    }

    static func multipleServiceTests(data: SwiftDataService, preferences: UserDefaults, models: LanguageModelStore) async throws {
        defer { preferences.removeObject(forKey: OpenAIServices.preferencesKey) }
        let a = OpenAIService(name: "Alpha", models: "shared-model\nvendor/model:revision", enabled: true)
        var b = OpenAIService(name: "Beta", models: "shared-model", enabled: true)
        try OpenAIServices.save([a, b], in: preferences)
        try await models.loadModels()
        let first = models.models.first { $0.name == a.modelName("shared-model") }!
        let second = models.models.first { $0.name == b.modelName("shared-model") }!
        let revision = models.models.first { $0.name == a.modelName("vendor/model:revision") }!
        precondition(first !== second && first.requestModelID == second.requestModelID)
        precondition(first.openAIServiceID == a.id && second.openAIServiceID == b.id)
        precondition(first.displayName == "Alpha · shared-model" && second.displayName == "Beta · shared-model")
        precondition(revision.requestModelID == "vendor/model:revision")
        models.setModel(model: second)
        preferences.set(second.name, forKey: "defaultMLXModel")
        let history = ConversationSD(name: "Multi-service fixture")
        history.model = second
        try data.createConversation(history)
        b.name = "Renamed Beta"
        try OpenAIServices.save([a, b], in: preferences)
        try await models.loadModels()
        precondition(models.selectedModel === second && second.displayName == "Renamed Beta · shared-model")
        let reopened = LanguageModelStore(swiftDataService: data, preferences: preferences)
        try await reopened.loadModels()
        precondition(reopened.selectedModel?.name == second.name && reopened.selectedModel?.openAIServiceID == b.id)
        let automatic = AutomaticResponseSpeech(preferences: preferences, speak: { _ in preconditionFailure("Failed request was spoken") }, stop: {})
        let chat = ConversationStore(swiftDataService: data, preferences: preferences, automaticSpeech: automatic)
        let question = "What is selected?"
        chat.sendPrompt(userPrompt: question, model: second,
                        requestPrompt: question + "\n\nSelected text:\nreader excerpt fixture",
                        requestInstructions: "reader source instruction fixture",
                        expectedGenerationEndpoint: URL(string: "https://other.fixture.invalid/v1/responses")!)
        let previewStart = Date()
        while chat.conversationState == .loading && Date().timeIntervalSince(previewStart) < 5 {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error(let error) = chat.conversationState { precondition(error.contains("endpoint changed")) }
        else { preconditionFailure("Mismatched reader request endpoint was accepted") }
        let readerConversation = chat.selectedConversation!
        let readerMessages = try data.fetchMessages(readerConversation.id)
        precondition(readerConversation.name == question && readerMessages.map(\.role) == ["user", "assistant"])
        precondition(readerMessages[0].content == question && readerMessages[1].content.isEmpty)
        print("PASS: Chat history saves the reader's question without the attached source text or request instructions")

        b.enabled = false
        try OpenAIServices.save([a, b], in: preferences)
        try await models.loadModels()
        precondition(!models.models.contains { $0.name == second.name })
        try await chat.selectConversation(history)
        chat.sendPrompt(userPrompt: "Disabled service", model: second)
        let started = Date()
        while chat.conversationState == .loading && Date().timeIntervalSince(started) < 5 { try await Task.sleep(for: .milliseconds(20)) }
        if case .error(let error) = chat.conversationState { precondition(error.contains("disabled")) }
        else { preconditionFailure("Selected service was not routed independently") }
        #if os(macOS)
        let panel = CompletionsPanelVM(preferences: preferences)
        panel.selectedText = "Fixture text"
        AppStore.shared.notifications = []
        panel.sendPrompt(completion: CompletionInstructionSD(name: "Fixture", keyboardCharacterStr: "f", instruction: "Summarize", order: 0), model: second)
        let panelStart = Date()
        while panel.isReady && Date().timeIntervalSince(panelStart) < 5 { try await Task.sleep(for: .milliseconds(20)) }
        precondition(!panel.isReady && AppStore.shared.notifications.first?.message.contains("disabled") == true)
        #endif
        try OpenAIServices.save([a], in: preferences)
        try await models.loadModels()
        let savedConversations = try data.fetchConversations()
        precondition(savedConversations.contains { $0.id == history.id && $0.model?.name == second.name })
        do {
            _ = try await ChatGenerationService.generate(modelID: second.requestModelID, provider: second.provider,
                messages: [], preferences: preferences, openAIServiceID: second.openAIServiceID) { _, _ in }
            preconditionFailure("Removed service fell back")
        } catch { precondition(error.localizedDescription.contains("removed")) }
        let savedModels = try data.fetchModels()
        precondition(savedModels.contains { $0.name == "openai:legacy-model" })
        print("PASS: same-name service menu models, stable selection/rename/reload, raw revision IDs, main chat and quick completion service routing, removed-service history retained")
    }

    static func waitForCompletion(_ chat: ConversationStore) async throws {
        let start = Date()
        while chat.conversationState == .loading && Date().timeIntervalSince(start) < 60 {
            try await Task.sleep(for: .milliseconds(20))
        }
        if case .error(let error) = chat.conversationState { fatalError(error) }
        precondition(chat.conversationState == .completed)
    }
}
