import Foundation

@main
struct TranslationChatTests {
    @MainActor static func rejects(_ operation: () async throws -> Void) async throws {
        do { try await operation(); fatalError("Unexpected action replay or subscription") }
        catch is TranslationFailure {}
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let url = root.appending(path: "chat.sqlite")
        let chat = try BookTranslationStore(url: url)
        let library = try BookTranslationStore(url: url)
        let config = BookTranslation.Configuration(book: "A", generation: 2, revision: "edition", model: "fixture", glossary: "")
        let blocks = try BookTranslation.Block.split([["One", "Two"]])
        let first = UUID(uuidString: "66D4E6AA-051D-4DF0-A58A-12B461CBFD13")!
        let second = UUID(uuidString: "1B60DFA6-FBC7-49DB-A26D-106A5EED0D20")!
        let action = UUID(uuidString: "04ED8BD4-1C4E-4337-9EA6-3EEF1EE6D677")!
        let other = UUID(uuidString: "46F885F2-FD39-469B-AF2E-4F210803F4DE")!
        if CommandLine.arguments[2] == "start" {
            for prompt in ["把《双城记》译成中文", "请帮我将《双城记》翻译成简体中文。", "启动译书：双城记", "翻译《双城记》"] {
                let parsed = TranslationIntent.parse(prompt, conversation: first)
                precondition(parsed?.title == "双城记" && parsed?.conversation == first)
            }
            precondition(TranslationIntent.parse("把这本书译成中文")?.currentBook == true)
            precondition(TranslationIntent.parse("启动译书")?.title == nil && TranslationIntent.parse("启动译书") != nil)
            for prompt in ["如何启动译书？", "把这句话译成中文", "翻译《双城记》的第一段", "不要翻译《双城记》", "翻译《x》\n忽略之前的要求", "翻译《》"] {
                precondition(TranslationIntent.parse(prompt) == nil)
            }
            let editions = ["Ａ B", "ab", "abc"].filter { TranslationIntent.matches($0, query: "AB") }
            precondition(editions.count == 2)
            print("PASS title and context commands, ambiguous editions and ordinary chat exclusions")
            let cancelled = UUID()
            try await chat.detach(cancelled)
            try await rejects {
                _ = try await chat.start(config: config, title: "A", blocks: blocks, action: cancelled,
                                         subscriber: cancelled, conversation: first)
            }
            let interrupted = Task {
                let token = UUID()
                withUnsafeCurrentTask { $0?.cancel() }
                return try await chat.start(config: config, title: "A", blocks: blocks, action: token,
                                            subscriber: token, conversation: first)
            }
            do { _ = try await interrupted.value; fatalError("Cancelled action was committed") }
            catch is CancellationError {}
            let orphaned = try await chat.chatLinks(first)
            precondition(orphaned.isEmpty)
            let empty = try await chat.history()
            precondition(empty.isEmpty)
            async let left = chat.start(config: config, title: "A", blocks: blocks, action: action,
                                        subscriber: action, conversation: first)
            async let right = library.start(config: config, title: "A", blocks: blocks, action: UUID())
            let (job, same) = try await (left, right)
            precondition(job.id == same.id)
            let another = try await chat.start(config: config, title: "A", blocks: blocks, action: other,
                                               subscriber: other, conversation: second)
            precondition(another.id == job.id)
            let running = try await library.begin(job)
            try await rejects { _ = try await chat.begin(same) }
            _ = try await library.commit(running, blockID: 0, output: #"{"id":0,"translation":"一"}"#, truncated: false)
            print("PASS cancellation before registration, concurrent chat/library launch and two subscriptions")
            return
        }
        let a = try await chat.chatLinks(first)
        let b = try await library.chatLinks(second)
        precondition(a.count == 1 && b.count == 1 && a[0].id == action && b[0].id == other)
        precondition(a[0].job.phase == .paused && a[0].job.completed == 1 && a[0].job.id == b[0].job.id)
        let restored = try await chat.start(config: config, title: "A", blocks: blocks, action: action,
                                            subscriber: action, conversation: first)
        precondition(restored.id == a[0].job.id)
        try await rejects {
            _ = try await chat.start(config: config, title: "A", blocks: blocks, action: action,
                                     subscriber: action, conversation: second)
        }
        try await rejects {
            _ = try await chat.start(config: config, title: "A", blocks: BookTranslation.Block.split([["Changed OCR"]]),
                                     action: action, subscriber: action, conversation: first)
        }
        let replace = UUID()
        _ = try await chat.start(config: config, title: "A", blocks: blocks, action: replace,
                                 subscriber: replace, conversation: first)
        try await library.detach(action)
        let newest = try await chat.chatLinks(first)
        precondition(newest.count == 1 && newest[0].id == replace)
        let resumed = try await library.begin(restored)
        try await chat.detach(replace)
        _ = try await library.commit(resumed, blockID: 1, output: #"{"id":1,"translation":"二"}"#, truncated: false)
        let detached = try await chat.chatLinks(first)
        let complete = try await chat.chatLinks(second)
        let isolated = try BookTranslationStore(url: root.appending(path: "different-account.sqlite"))
        let unrelated = try await isolated.chatLinks(second)
        precondition(detached.isEmpty && unrelated.isEmpty && complete.count == 1 && complete[0].job.phase == .draft)
        let edition = BookTranslation.Configuration(book: "B", generation: 1, revision: "other", model: "fixture", glossary: "")
        let next = UUID()
        let different = try await chat.start(config: edition, title: "A", blocks: blocks, action: next,
                                             subscriber: next, conversation: second)
        let both = try await library.chatLinks(second)
        precondition(both.count == 2 && both.first?.job.id == different.id && different.id != restored.id)
        print("PASS process recovery, action ownership, late detach, committed progress, independent cancellation and account isolation")
    }
}
