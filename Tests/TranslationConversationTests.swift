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
            print("PASS SwiftData restart, retained model, clean message history, task link and stale conversation guard")
        }
    }
}
