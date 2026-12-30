//
//  SamplePrompt.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//


import Foundation

struct SamplePrompts: Identifiable, Hashable, Sendable {
    enum SamplePromptType {
        case question
        case action
        
        var icon: String {
            switch self {
            case .question:
                return "questionmark.circle"
            case .action:
                return "lightbulb.circle"
            }
        }
    }
    
    var prompt: String
    var type: SamplePromptType
    
    var id: String {
        prompt
    }
}

// MARK: - Sample Data
extension SamplePrompts {
    static let samples: [SamplePrompts] = [
        .init(prompt: "Give me phrases to learn in a new language", type: .action),
        .init(prompt: "Act like Mowgli from The Jungle Book and answer questions", type: .action),
        .init(prompt: "How to center div in HTML?", type: .question),
        .init(prompt: "What's unique about Go programming language?", type: .question),
        .init(prompt: "Give 10 gift ideas for best friend", type: .action),
        .init(prompt: "Write a text message asking a friend to be my plus-one at a wedding", type: .action),
        .init(prompt: "Explain supercomputers like I'm five years old", type: .action),
        .init(prompt: "How to do personal taxes in USA?", type: .question),
        .init(prompt: "What are the largest cities in USA in population? Give a table", type: .question),
        .init(prompt: "Give me ideas about New Years resolutions", type: .action),
        .init(prompt: "What is bubble sort? Write example in python", type: .question)
    ]
    
    static var shuffled: [SamplePrompts] {
        return samples.shuffled()
    }
}


extension SamplePrompts {
    static func instruction(chinese: Bool, reading: Bool) -> String {
        let topics = reading
            ? ["argument", "analogy", "evidence", "assumptions", "applications", "key terms", "counterexample", "open questions"]
            : ["science", "language", "travel", "writing", "history", "coding", "art", "food", "creativity", "nature", "design"]
        let scope = reading ? "Each prompt should work about any current book page, without knowing its contents."
            : "Each prompt should be self-contained, concrete and useful."
        return """
        Write four distinct short prompts a user could ask an AI assistant in \(chinese ? "Simplified Chinese" : "English").
        \(scope) One per topic: \(topics.shuffled().prefix(4).joined(separator: ", ")).
        Return only a JSON array of four strings. No answers, numbering, URLs or explanations.
        Keep each under \(chinese ? 26 : 70) characters.
        """
    }

    static func parse(_ text: String) -> [Self] {
        guard text.utf8.count <= 8192, let start = text.firstIndex(of: "["), let end = text.lastIndex(of: "]"),
              start < end, let items = try? JSONDecoder().decode([String].self, from: Data(text[start...end].utf8))
        else { return [] }
        var seen = Set<String>()
        var result: [Self] = []
        for item in items {
            let value = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (4...100).contains(value.count), value.rangeOfCharacter(from: .controlCharacters) == nil,
                  !value.contains("://"), seen.insert(value.lowercased()).inserted else { continue }
            result.append(.init(prompt: value, type: value.hasSuffix("?") || value.hasSuffix("？") ? .question : .action))
            if result.count == 4 { return result }
        }
        return result
    }
}
