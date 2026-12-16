#if os(macOS)
import Foundation

/// A local, deliberately narrow command grammar. Never parse model output,
/// pasted multi-line passages, or edits to previous chat messages.
struct TranslationIntent: Identifiable, Sendable {
    let id = UUID()
    let title: String?
    let currentBook: Bool
    let conversation: UUID?

    static func parse(_ prompt: String, conversation: UUID? = nil) -> Self? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 256, !text.contains(where: \.isNewline) else { return nil }
        if text.wholeMatch(of: /(?:请)?(?:帮我)?(?:启动译书|开始译书|整书翻译)[。！!]?/) != nil {
            return Self(title: nil, currentBook: false, conversation: conversation)
        }
        let raw: Substring
        if let command = text.wholeMatch(of: /(?:请)?(?:帮我)?(?:把|将)?\s*(《[^《》]+》|这本书|当前书籍|当前这本书|全书|整本书)\s*(?:翻译成|译成|翻成)(?:简体)?中文(?:书)?[。！!]?/) {
            raw = command.1
        } else if let command = text.wholeMatch(of: /(?:请)?(?:帮我)?(?:启动译书|开始译书|整书翻译|翻译整本书|翻译)\s*[：:]?\s*(《[^《》]+》|这本书|当前书籍|整本书|全书)[。！!]?/) {
            raw = command.1
        } else if let command = text.wholeMatch(of: /(?:启动译书|开始译书|整书翻译)(?:[：:]|\s+)\s*([^《》？?。！!]+)/) {
            return Self(title: String(command.1).trimmingCharacters(in: .whitespaces), currentBook: false, conversation: conversation)
        } else { return nil }
        if raw.first == "《" {
            let name = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return Self(title: name, currentBook: false, conversation: conversation)
        }
        return Self(title: nil, currentBook: true, conversation: conversation)
    }

    static func matches(_ title: String, query: String) -> Bool {
        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .filter { !$0.isWhitespace }
        }
        return normalized(title) == normalized(query)
    }
}
#endif
