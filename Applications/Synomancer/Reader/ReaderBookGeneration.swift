import Foundation

struct ReaderBookGeneration: Codable, Equatable, Hashable, Sendable {
    let bookID: String
    let number: Int

    var key: String { "\(bookID):\(number)" }

    var isValid: Bool {
        ReaderCloudMerge.isFingerprint(bookID) && (0...Int(Int32.max)).contains(number)
    }

    var originalFilenameStem: String { number == 0 ? bookID : "\(bookID).\(number)" }
}

struct ReaderBookClosure: Codable, Equatable, Sendable {
    let scope: ReaderBookGeneration
    let format: ReaderFormat
    let closedAt: Date

    var id: String { scope.key }
}

struct ReaderRecoveredMark: Sendable {
    let scope: ReaderBookGeneration
    let kind: ReaderRecordKind
    let id: String
    let payload: Data
}

struct ReaderClosedFile: Sendable {
    enum Kind: String {
        case original, revision, recognition
    }

    let kind: Kind
    let filename: String
    let fingerprint: String

    var directory: String {
        switch kind {
        case .original: "Books"
        case .revision: "PDF Revisions"
        case .recognition: "PDF Recognition"
        }
    }
}

extension ReaderPendingChange {
    func scope() throws -> ReaderBookGeneration? {
        switch kind {
        case .collection, .bookClosure:
            return nil
        case .book:
            let fields = try payload.map { try JSONDecoder().decode(ScopeFields.self, from: $0) }
            return .init(bookID: id, number: fields?.libraryGeneration ?? 0)
        case .membership, .bookmark, .pdfMark, .textMark, .pdfRevision:
            guard let payload else { return nil }
            let fields = try JSONDecoder().decode(ScopeFields.self, from: payload)
            guard let bookID = fields.bookID else { throw ReaderFailure.invalidCloudData }
            return .init(bookID: bookID, number: fields.libraryGeneration ?? 0)
        }
    }

    func catalogRecordKey() throws -> String {
        if kind == .book, let scope = try scope(), scope.number > 0 { return scope.key }
        return id
    }

    private struct ScopeFields: Decodable {
        let bookID: String?
        let libraryGeneration: Int?
    }
}
