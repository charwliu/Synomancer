import SwiftUI
import SwiftData

// This suite exercises conversation persistence without image or speech I/O.
extension Image {
    func render() -> NSImage? { fatalError("Unexpected image request") }
}
extension NSImage {
    func compressImageData() -> Data? { fatalError("Unexpected image request") }
}
struct AutomaticResponseSpeech {
    func cancel() {}
    func responseCompleted(_ text: String) { fatalError("Unexpected generation") }
}

@main @MainActor
struct TranslationConversationTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let schema = Schema([LanguageModelSD.self, ConversationSD.self, MessageSD.self, CompletionInstructionSD.self])
        let config = ModelConfiguration(schema: schema, url: root.appending(path: "chat.store"), cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: config)
        let data = SwiftDataService(modelContainer: container)
        let chat = ConversationStore(swiftDataService: data)
        let id = UUID(uuidString: "77CA54B0-0159-4FB1-BB49-9B6C0027F689")!
        let db = try BookTranslationStore(url: root.appending(path: "tasks.sqlite"))
        if CommandLine.arguments[2] == "start" {
            let model = LanguageModelSD(name: "openai:fixture", modelProvider: .openai)
            try data.saveModels(models: [model])
            let bound = try chat.translationConversation(expected: nil, newID: id, model: model)
            let retry = try chat.translationConversation(expected: nil, newID: id, model: model)
            precondition(bound == id && retry == bound && chat.conversations.count == 1)
            let task = BookTranslation.Configuration(book: "source", generation: 1, revision: "A", model: "fixture", glossary: "")
            let action = UUID()
            _ = try await db.start(config: task, title: "Private title", blocks: BookTranslation.Block.split([["private text"]]),
                                   action: action, subscriber: action, conversation: bound)
            print("PASS confirmed new conversation and idempotent binding")
        } else {
            try await chat.loadConversations()
            precondition(chat.conversations.count == 1)
            try await chat.selectConversation(chat.conversations[0])
            let restored = try chat.translationConversation(expected: id, newID: UUID(), model: nil)
            let links = try await db.chatLinks(restored)
            precondition(links.count == 1 && links[0].job.title == "Private title")
            precondition(chat.selectedConversation?.model?.name == "openai:fixture" && chat.messages.isEmpty)
            do {
                _ = try chat.translationConversation(expected: UUID(), newID: UUID(), model: nil)
                fatalError("Accepted a stale conversation")
            } catch {}
            try await checkDiscovery(data, root: root, saved: chat.selectedConversation!.model!)
            try await checkDailyDeletion(chat, data: data, container: container)
            print("PASS SwiftData restart, retained model, clean message history, task link and stale conversation guard")
        }
    }

    static func checkDiscovery(_ data: SwiftDataService, root: URL, saved: LanguageModelSD) async throws {
        let domain = "Synomancer.DiscoveryTests." + UUID().uuidString
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        preferences.set(root.path, forKey: SpeechCacheAccess.homeKey)
        let service = OpenAIService(id: OpenAIService.legacyID, models: "fixture\nsecond", enabled: true)
        try OpenAIServices.save([service], in: preferences)
        let store = LanguageModelStore(swiftDataService: data, preferences: preferences)
        try await store.loadModels()
        store.setModel(modelName: "openai:second")
        try await store.loadModels()
        let persisted = try data.fetchModels()
        precondition(persisted.count == 2 && store.models.first === saved)
        precondition(store.selectedModel?.name == "openai:second")
        let choices = try store.configuredRemoteModels()
        precondition(choices.count == 2 && choices.first !== saved)
        print("PASS model refresh reuses conversation models, retains selection and isolates remote choices")
    }

    static func checkDailyDeletion(_ chat: ConversationStore, data: SwiftDataService, container: ModelContainer) async throws {
        let day = Calendar.current.dateInterval(of: .day, for: Date(timeIntervalSince1970: 1_710_072_000))!
        let dates = [day.start.addingTimeInterval(-1), day.start, day.end.addingTimeInterval(-1), day.end]
        for (index, date) in dates.enumerated() {
            let conversation = ConversationSD(name: "day-\(index)", updatedAt: date)
            conversation.createdAt = day.start.addingTimeInterval(-3600)
            try data.createConversation(conversation)
            let message = MessageSD(content: conversation.name, role: "user")
            message.conversation = conversation
            try data.createMessage(message)
            if index == 3 { try await chat.selectConversation(conversation) }
        }
        try await chat.loadConversations()
        chat.deleteDailyConversations(day.start.addingTimeInterval(3600))
        precondition(chat.conversations.count == 3 && chat.selectedConversation?.name == "day-3")
        precondition(chat.messages.map(\.content) == ["day-3"])
        let saved = try ModelContext(container).fetch(FetchDescriptor<MessageSD>())
        precondition(saved.map(\.content).sorted() == ["day-0", "day-3"])
        chat.deleteDailyConversations(day.end)
        precondition(chat.selectedConversation == nil && chat.messages.isEmpty && chat.conversations.count == 2)
        print("PASS daily deletion respects update dates, midnight boundaries, message cascade and selection")
    }
}
