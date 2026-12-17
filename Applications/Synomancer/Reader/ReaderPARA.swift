import Foundation

enum ReaderPARA {
    enum Category: String, Codable, CaseIterable, Sendable {
        case project, area, resource

        var label: String {
            switch self {
            case .project: "项目"
            case .area: "领域"
            case .resource: "资源"
            }
        }
    }

    enum Member: Hashable, Sendable, Identifiable {
        case book(ReaderBookGeneration)
        case note(UUID)
        case knowledge(UUID)

        var id: String { key }
        var key: String {
            switch self {
            case .book(let scope): "book:\(scope.key)"
            case .note(let id): "note:\(id.uuidString)"
            case .knowledge(let id): "knowledge:\(id.uuidString)"
            }
        }

        init?(key: String) {
            let parts = key.components(separatedBy: ":")
            if parts.count == 3, parts[0] == "book", let number = Int(parts[2]) {
                let scope = ReaderBookGeneration(bookID: parts[1], number: number)
                guard scope.isValid else { return nil }
                self = .book(scope)
            } else if parts.count == 2, let id = UUID(uuidString: parts[1]) {
                switch parts[0] {
                case "note": self = .note(id)
                case "knowledge": self = .knowledge(id)
                default: return nil
                }
            } else { return nil }
            guard self.key == key else { return nil }
        }
    }

    struct Details: Codable, Sendable, Equatable {
        let id: UUID
        var category: Category
        var name: String
        var goal = ""
        var completion = ""
        var nextStep = ""
        var archived = false
        var updated = Date.now
        var version = UUID()
    }

    struct Group: Identifiable, Sendable, Equatable {
        var details: Details
        var members: [Member] = []
        var id: UUID { details.id }
    }

    struct Catalog: Sendable {
        let scope: UUID
        let groups: [Group]
        let titles: [Member: String]
    }

    enum Destination: Sendable {
        case book(ReaderBook)
        case note(UUID)
        case knowledge(ReaderKnowledgeBase)
    }
}
