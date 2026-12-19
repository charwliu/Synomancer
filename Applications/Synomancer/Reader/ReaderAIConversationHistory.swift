import CryptoKit
import Foundation

enum ReaderAIConversationSource: Codable, Hashable, Sendable {
    case book(ReaderBookGeneration, revision: String?)
    case note(UUID)

    var bookScope: ReaderBookGeneration? {
        if case .book(let scope, _) = self { return scope }
        return nil
    }

    var isValid: Bool {
        switch self {
        case .book(let scope, let revision):
            scope.isValid && (revision.map { UUID(uuidString: $0) != nil && $0 == $0.lowercased() } ?? true)
        case .note:
            true
        }
    }

    var storageKey: String {
        let components: [String]
        switch self {
        case .book(let scope, let revision):
            components = ["book", scope.bookID, String(scope.number), revision?.lowercased() ?? ""]
        case .note(let id):
            components = ["note", id.uuidString]
        }
        return SHA256.hash(data: Data(components.joined(separator: "/").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// A completed question and its formal answer are committed together. The
/// parent's ID identifies the earlier answer to which the question replies.
struct ReaderAIRecordedTurn: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var source: ReaderAIConversationSource
    let generation: Int
    let parentID: UUID?
    let createdAt: Date
    let question: String
    let answer: String
    var citations: ReaderAICitationReview? = nil
    var currentScope: ReaderAICurrentText.Scope? = nil

    var recordID: String { source.storageKey + ":" + id.uuidString }

    var isValid: Bool {
        source.isValid && (0...Int(Int32.max)).contains(generation) && parentID != id
            && createdAt.timeIntervalSinceReferenceDate.isFinite
            && !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && question.utf8.count <= 16 * 1024
            && !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && answer.utf8.count <= 96 * 1024
            && (citations?.isValid(for: answer) ?? true)
            && (citations?.verifiedReferences.allSatisfy { $0.target.belongs(to: source) } ?? true)
            && (currentScope.map { source.bookScope != nil && $0.isValid } ?? true)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.source == rhs.source && lhs.generation == rhs.generation
            && lhs.parentID == rhs.parentID && lhs.createdAt == rhs.createdAt
            && lhs.question.utf8.elementsEqual(rhs.question.utf8) && lhs.answer.utf8.elementsEqual(rhs.answer.utf8)
            && lhs.citations == rhs.citations && lhs.currentScope == rhs.currentScope
    }
}

/// Independent devices closing the same generation publish the same record.
struct ReaderAIConversationClosure: Codable, Equatable, Sendable {
    var source: ReaderAIConversationSource
    let generation: Int

    var recordID: String { source.storageKey + ":" + String(generation) }
    var isValid: Bool { source.isValid && (0..<Int(Int32.max)).contains(generation) }
}

struct ReaderAIConversationHistory: Sendable {
    let generation: Int
    let turns: [ReaderAIRecordedTurn]
    let heads: [ReaderAIRecordedTurn]
    private let byID: [UUID: ReaderAIRecordedTurn]

    init(generation: Int, records: [ReaderAIRecordedTurn]) {
        self.generation = generation
        let current = records.filter { $0.generation == generation }
        let children = Dictionary(grouping: current, by: \.parentID)
        // Only publish turns connected to a root. A missing parent, or a
        // cycle, stays outside the visible conversation until a valid chain exists.
        var queue = children[nil, default: []]
        var reached: [UUID: ReaderAIRecordedTurn] = [:]
        var visited = 0
        while visited < queue.count {
            let turn = queue[visited]
            visited += 1
            guard reached.updateValue(turn, forKey: turn.id) == nil else { continue }
            queue.append(contentsOf: children[turn.id, default: []])
        }
        byID = reached
        turns = reached.values.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        heads = turns.filter { children[$0.id, default: []].isEmpty }
    }

    func contains(_ id: UUID) -> Bool { byID[id] != nil }

    func branch(endingAt id: UUID?) -> [ReaderAIRecordedTurn] {
        var reverse: [ReaderAIRecordedTurn] = []
        var cursor = id ?? heads.last?.id
        while let current = cursor.flatMap({ byID[$0] }) {
            reverse.append(current)
            cursor = current.parentID
        }
        return reverse.reversed()
    }
}

enum ReaderAIConversationError: LocalizedError {
    case changed
    case sourceUnavailable
    case turnTooLarge

    var errorDescription: String? {
        switch self {
        case .changed: String(appLocalized: "This conversation changed. Refresh it before continuing.")
        case .sourceUnavailable: String(appLocalized: "The source note is unavailable.")
        case .turnTooLarge: String(appLocalized: "The question or answer is too large to save in the reader conversation.")
        }
    }
}

extension ReaderPendingChange {
    func aiHistorySource() throws -> ReaderAIConversationSource? {
        guard let payload else { return nil }
        switch kind {
        case .aiTurn: return try JSONDecoder().decode(ReaderAIRecordedTurn.self, from: payload).source
        case .aiClosure: return try JSONDecoder().decode(ReaderAIConversationClosure.self, from: payload).source
        default: return nil
        }
    }
}

struct ReaderAIHistoryNoteID: Decodable {
    let noteID: UUID
}
