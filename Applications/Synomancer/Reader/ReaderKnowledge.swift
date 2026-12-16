import Foundation

struct ReaderKnowledgeBase: Codable, Identifiable, Equatable, Sendable {
    enum Member: Hashable, Codable, Sendable {
        case note(UUID)
        case book(String, Int)
    }

    struct Entry: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let member: Member
    }

    let id: UUID
    var name: String
    var entries: [Entry]
    var revision: Int
}

struct ReaderKnowledgeReference: Codable, Equatable, Sendable {
    let base: UUID
    let entry: ReaderKnowledgeBase.Entry
    let revision: String
    let unit: Int
    let passage: Int
    let start: Int
    let label: String
}

struct ReaderKnowledgeItem: Identifiable, Sendable {
    let id: ReaderKnowledgeBase.Member
    let title: String
}

struct ReaderKnowledgeHit: Identifiable, Sendable {
    let id = UUID()
    let reference: ReaderKnowledgeReference
    let title: String
    let text: String
}

struct ReaderKnowledgeResults: Sendable {
    var hits: [ReaderKnowledgeHit] = []
    var coverage: [String] = []
}

struct ReaderKnowledgeError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}
