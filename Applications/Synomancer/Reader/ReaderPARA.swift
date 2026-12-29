import CryptoKit
import Foundation
import Observation

enum ReaderPARA {
    // SwiftUI can still access a field binding while removing its editor.
    // Give every edit a separate lifetime, even when reopening the same group.
    @MainActor @Observable
    final class EditSession {
        var group: Group
        let expectedVersion: UUID?
        private(set) var origins = [Member: ArchiveOrigin]()

        func select(_ member: Member, included: Bool, from archive: Group?) {
            guard group.members.contains(member) != included else { return }
            if included {
                group.members.append(member)
                origins[member] = archive.map(ArchiveOrigin.init)
            } else {
                group.members.removeAll { $0 == member }
                origins[member] = nil
            }
        }

        init(_ group: Group, expectedVersion: UUID?) {
            self.group = group
            self.expectedVersion = expectedVersion
        }
    }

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

    struct ArchiveOrigin: Sendable {
        let groupID: UUID
        let version: UUID

        init(_ group: Group) {
            groupID = group.id
            version = group.details.version
        }
    }

    struct Manifest: Encodable, Equatable, Sendable {
        struct Entry: Encodable, Equatable, Sendable {
            let position: Int
            let key: String?
            let title: String?
            let available: Bool
        }

        let formatVersion = 1
        let project: Details
        let members: [Entry]

        var missing: Int { members.filter { !$0.available }.count }

        func json() throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(self)
        }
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

/// Names only. Sidebar navigation must not load note bodies, book files or search indexes.
struct ReaderOrganizationSidebar: Sendable, Equatable {
    struct Item: Identifiable, Sendable, Equatable {
        let id: UUID
        let name: String
    }

    struct BookGroup: Identifiable, Sendable, Equatable {
        let id: UUID
        let version: UUID
        let category: ReaderPARA.Category
        let name: String
        let books: Set<ReaderBookGeneration>
    }

    var bookGroups: [BookGroup] = []
    var bases: [Item] = []
    var groups: [ReaderPARA.Category?: [Item]] = [:]
}

extension Notification.Name {
    static let readerOrganizationChanged = Self("Synomancer.readerOrganizationChanged")
}

extension ReaderLibrary {
    @discardableResult
    func removeBooksFromPARA(_ books: [ReaderBookGeneration], scope: UUID, groupID: UUID,
                             expected: UUID) throws -> ReaderPARA.Group {
        let db = try knowledgeDatabase(scope)
        guard var group = try db.paraGroups().first(where: { $0.id == groupID }),
              !group.details.archived, group.details.version == expected else {
            throw ReaderKnowledgeError("分组已变化，请刷新后重试。")
        }
        let selected = Set(books.map(ReaderPARA.Member.book))
        let count = group.members.count
        group.members.removeAll { selected.contains($0) }
        guard group.members.count != count else { return group }
        return try savePARA(scope: scope, group: group, expected: expected)
    }

    func organizationSidebar() throws -> ReaderOrganizationSidebar {
        let db = try knowledgeDatabase(researchLocation().scope)
        return try db.transaction {
            var result = ReaderOrganizationSidebar()
            result.bases = try db.knowledgeBases().map { .init(id: $0.id, name: $0.name) }
            for group in try db.paraGroups() {
                let details = group.details
                let category = details.archived ? nil : details.category
                result.groups[category, default: []].append(.init(id: details.id, name: details.name))
                guard let category else { continue }
                let books = Set(group.members.compactMap { member -> ReaderBookGeneration? in
                    if case .book(let generation) = member { return generation }
                    return nil
                })
                if !books.isEmpty {
                    result.bookGroups.append(.init(id: group.id, version: details.version, category: category,
                                                   name: details.name, books: books))
                }
            }
            return result
        }
    }
}

struct ReaderComparison: Sendable {
    struct Material: Hashable, Identifiable, Sendable {
        let member: ReaderPARA.Member
        let title: String
        var base: UUID?
        var baseRevision: Int?
        var web: UUID?
        var id: String { (base?.uuidString ?? "project") + ":" + member.key + (web?.uuidString ?? "") }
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
        var hit: ReaderKnowledgeHit?
        var indexed: ReaderSearchHit?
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
            let web = row.material.web == nil ? nil : row.hit?.reference
            let revision = (evidence?.revision ?? web?.revision).map { String($0.prefix(12)) } ?? "—"
            let label = "\(index + 1). \(row.material.title)"
            let position = evidence?.citation.target.label ?? web.map { "\($0.label) · UTF-8 \($0.start)" } ?? "待核对"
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

struct ReaderAssembly: Sendable {
    struct Changed: Error {}
    struct Part: Identifiable, Sendable {
        let id = UUID()
        let noteID: UUID
        let revision: UUID
        let block: Int
        var heading = ""
    }

    struct Source: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let label: String
        let citation: ReaderSourceCitation
        var bytes: Range<Int>?
        let digest: Data

        static let marker = "出处 · "

        static func checksum(_ data: Data, id: UUID, citation: ReaderSourceCitation, label: String) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var hash = SHA256()
            hash.update(data: Data(id.uuidString.utf8))
            hash.update(data: try encoder.encode(citation))
            hash.update(data: Data(label.utf8))
            hash.update(data: data)
            return Data(hash.finalize())
        }

        func passage(in data: Data) -> Data? {
            guard let bytes, bytes.lowerBound >= 0, !bytes.isEmpty, bytes.upperBound <= data.count,
                  citation.source.isValid, citation.target.isValid, citation.target.belongs(to: citation.source),
                  case .note = citation.target.anchor else { return nil }
            guard Self.isWholeBlock(bytes, in: data) else { return nil }
            let slice = data[bytes]
            guard (try? Self.checksum(slice, id: id, citation: citation, label: label)) == digest else { return nil }
            return slice
        }

        private static func isWholeBlock(_ range: Range<Int>, in data: Data) -> Bool {
            let newlines: [UInt8] = [10, 13]
            return (range.lowerBound == 0 || newlines.contains(data[range.lowerBound - 1]))
                && (range.upperBound == data.count || newlines.contains(data[range.upperBound]))
        }

        func relocated(from previous: Data, to data: Data) -> Self {
            var copy = self
            copy.bytes = nil
            guard let text = passage(in: previous), let range = data.range(of: text),
                  data.range(of: text, options: .backwards) == range, Self.isWholeBlock(range, in: data) else { return copy }
            copy.bytes = range
            return copy
        }
    }

    let project: ReaderPARA.Group
    var title = ""
    var target: UUID?
    var parts = [Part]()
    var includeArchives = false
    var includeProjects = false

    struct Preview: Sendable {
        let project: ReaderPARA.Group
        let revision: ReaderNoteRevision
        let added: [Source]
        var includeArchives = false
        var includeProjects = false
    }
}
