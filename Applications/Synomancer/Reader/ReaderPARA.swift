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

struct ReaderComparison: Sendable {
    struct Material: Hashable, Identifiable, Sendable {
        let member: ReaderPARA.Member
        let title: String
        var base: UUID?
        var baseRevision: Int?
        var id: String { (base?.uuidString ?? "project") + ":" + member.key }
    }

    struct Evidence: Equatable, Sendable {
        let citation: ReaderSourceCitation
        let revision: String
        let text: String
        var partial = false
    }

    enum Status: String, CaseIterable, Sendable {
        case pending = "待查"
        case answered = "有回答"
        case disagreement = "分歧"
        case absent = "未涉及"
        case insufficient = "证据不足"

        var needsEvidence: Bool { self == .answered || self == .disagreement }
    }

    struct Row: Identifiable, Sendable {
        let id = UUID()
        let material: Material
        var unit = 1
        var paragraph = 1
        var evidence: Evidence?
        var wording = ""
        var term = ""
        var answer = ""
        var conditions = ""
        var status = Status.pending
    }

    struct Reference: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let label: String
        let prefix: String
        let citation: ReaderSourceCitation

        func matches(_ markdown: String) -> Bool {
            markdown.split(whereSeparator: \.isNewline).lazy.filter { $0.hasPrefix(prefix) }.prefix(2).count == 1
        }
    }

    let operation = UUID()
    let project: ReaderPARA.Group
    var question = ""
    var rows: [Row] = []
    var judgment = ""

    private func cell(_ input: String) -> String {
        let line = input.split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.reduce(into: "") { result, character in
            if character.isASCII, character.isPunctuation || character.isSymbol { result.append("\\") }
            result.append(character)
        }
    }

    func render() -> (source: Data, references: [Reference]) {
        var markdown = "---\nsynomancer-kind: literature\nproject-id: \(project.id.uuidString)\n---\n\n# \(cell(question))\n\n"
        markdown += "| 来源 | 修订 | 原文位置 | 作者原词 | 共同术语 | 回答 | 适用条件 | 状态 |\n"
        markdown += "| --- | --- | --- | --- | --- | --- | --- | --- |\n"
        var references = [Reference]()
        for (index, row) in rows.enumerated() {
            let evidence = row.evidence
            let revision = evidence.map { String($0.revision.prefix(12)) } ?? "—"
            let label = "\(index + 1). \(row.material.title)"
            let position = evidence?.citation.target.label ?? "待核对"
            let prefix = "| \(cell(label)) | \(cell(revision)) | \(cell(position)) |"
            if let evidence {
                references.append(.init(id: row.id, label: "\(label) · \(position) · \(revision)",
                                        prefix: prefix, citation: evidence.citation))
            }
            markdown += prefix + " " + [row.wording, row.term, row.answer, row.conditions, row.status.rawValue]
                .map(cell).joined(separator: " | ") + " |\n"
        }
        markdown += "\n## 综合判断\n\n" + judgment
        return (Data(markdown.utf8), references)
    }
}
