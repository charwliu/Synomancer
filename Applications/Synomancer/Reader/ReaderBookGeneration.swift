import Foundation
import Synchronization

/// An edition identity explicitly copied by a library backup restore.
/// The owning book or revision also supplies the book ID and file fingerprint.
struct ReaderRestoredBookSource: Codable, Hashable, Sendable {
    let generation: Int
    let revision: String?

    static func valid(_ sources: [Self]?, original: Bool) -> Bool {
        guard let sources else { return true }
        return Set(sources).count == sources.count && sources.allSatisfy { source in
            guard (0...Int(Int32.max)).contains(source.generation) else { return false }
            if original { return source.revision == nil }
            return source.revision.map { UUID(uuidString: $0) != nil && $0 == $0.lowercased() } ?? false
        }
    }

    static let field = "restoredCitationSources"

    static func read(_ value: Any?) throws -> [Self] {
        guard let value, !(value is NSNull) else { return [] }
        return try JSONDecoder().decode([Self].self, from: JSONSerialization.data(withJSONObject: value))
    }

    static func fields(_ sources: Set<Self>) -> [[String: Any]] {
        sources.sorted { ($0.generation, $0.revision ?? "") < ($1.generation, $1.revision ?? "") }.map { source in
            var fields: [String: Any] = ["generation": source.generation]
            fields["revision"] = source.revision
            return fields
        }
    }
}

struct ReaderBookClosure: Codable, Equatable, Sendable {
    let scope: ReaderBookGeneration
    let format: ReaderFormat
    let closedAt: Date

    var id: String { scope.key }
}

struct ReaderLegacyCloudAsset: Equatable, Sendable {
    let bookID: String
    let file: ReaderFileIdentity

    var scope: ReaderBookGeneration { .init(bookID: bookID, number: 0) }
}

struct ReaderRecoveredMark: Sendable {
    let scope: ReaderBookGeneration
    let kind: ReaderRecordKind
    let id: String
    let payload: Data
    let bookTitle: String?
}

struct ReaderRecoveredNote: Identifiable, Sendable {
    let scope: ReaderBookGeneration
    let kind: ReaderRecordKind
    let recordID: String
    let bookTitle: String
    let reference: String?
    let quote: String?
    let note: String?

    var id: String { "\(scope.key):\(kind.rawValue):\(recordID)" }

    init(_ mark: ReaderRecoveredMark) throws {
        scope = mark.scope
        kind = mark.kind
        recordID = mark.id
        bookTitle = mark.bookTitle ?? String(appLocalized: "Deleted Book")
        let decoder = JSONDecoder()
        switch mark.kind {
        case .pdfMark:
            let pdf = try decoder.decode(ReaderPDFMark.self, from: mark.payload)
            reference = String(appLocalized: "\(pdf.kind.name) · Page \(pdf.pageIndex + 1)")
            quote = pdf.kind.hasEditableText ? nil : pdf.contents
            note = pdf.kind.hasEditableText ? pdf.contents : nil
        case .textMark:
            let text = try decoder.decode(ReaderTextMark.self, from: mark.payload)
            reference = text.location.mayHaveTruncatedQuote ? String(appLocalized: "Saved excerpt only") : nil
            quote = text.location.quote
            note = text.note
        default:
            throw ReaderFailure.invalidCloudData
        }
    }
}

/// Keeps a closed generation's files available until its last reader releases them.
final class ReaderReadingLease: Sendable {
    private static let openBooks = Mutex<[URL: [ReaderBookGeneration: Int]]>([:])
    private static let cleanupLocks = Mutex<[URL: NSLock]>([:])
    private let root: URL
    private let scope: ReaderBookGeneration
    private let library: ReaderLibrary
    private let folderAccess: ReaderImportSource?

    init(root: URL, scope: ReaderBookGeneration, library: ReaderLibrary, folderAccess: ReaderImportSource? = nil) {
        self.root = root
        self.scope = scope
        self.library = library
        self.folderAccess = folderAccess
        Self.openBooks.withLock { $0[root, default: [:]][scope, default: 0] += 1 }
    }

    deinit {
        Self.openBooks.withLock { books in
            guard let count = books[root]?[scope] else { return }
            if count == 1 { books[root]?[scope] = nil }
            else { books[root]?[scope] = count - 1 }
            if books[root]?.isEmpty == true { books[root] = nil }
        }
        let library = library
        Task { try? await library.drainClosedFileCleanup() }
    }

    // Only content-addressed, verified library assets share a render session.
    // Linked folders, external files and migrated URLs keep per-open isolation.
    func permitsPDFSharing(_ url: URL, generation: ReaderBookGeneration, revision: ReaderPDFRevision?) -> Bool {
        guard folderAccess == nil, scope == generation, scope.isValid, url.isFileURL else { return false }
        let expected: URL
        if let revision {
            guard revision.bookID == scope.bookID, (revision.libraryGeneration ?? 0) == scope.number,
                  revision.file.isValid, revision.folderBacked != true else { return false }
            expected = root.appending(path: "PDF Revisions").appending(path: revision.file.fingerprint + ".pdf")
        } else {
            expected = root.appending(path: "Books").appending(path: scope.originalFilenameStem + ".pdf")
        }
        return url.standardizedFileURL == expected.standardizedFileURL
    }

    static func withOpenBooks<Value>(in root: URL, _ body: (Set<ReaderBookGeneration>) throws -> Value) rethrows -> Value {
        try openBooks.withLock { books in try body(Set(books[root]?.keys.map { $0 } ?? [])) }
    }

    static func cleanClosedFiles(in root: URL, _ clean: (Set<ReaderBookGeneration>) throws -> Void) rethrows {
        let lock = cleanupLocks.withLock { locks in
            if let existing = locks[root] { return existing }
            let created = NSLock()
            locks[root] = created
            return created
        }
        lock.lock()
        defer { lock.unlock() }
        // A new lease for a closed generation cannot open the book. Existing
        // readers are captured here without holding their lock during I/O.
        let readers = withOpenBooks(in: root) { $0 }
        try clean(readers)
    }
}

struct ReaderClosedFile: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable {
        case original, revision, derivedEPUB, recognition, pendingPDFEdit
    }

    let kind: Kind
    let filename: String
    let fingerprint: String

    var directory: String {
        switch kind {
        case .original: "Books"
        case .revision: "PDF Revisions"
        case .derivedEPUB: ReaderDerivedEPUB.directory
        case .recognition: "PDF Recognition"
        case .pendingPDFEdit: ReaderPendingPDFEdit.directory
        }
    }
}

struct ReaderBookTrashFile: Codable, Equatable, Sendable {
    enum Location: Codable, Equatable, Sendable {
        case linked(key: String, bookmarkDigest: Data)
        case managed(ReaderClosedFile)
    }

    let scope: ReaderBookGeneration?
    let location: Location
    let identity: ReaderFileIdentity
    let stamp: ReaderLibrary.FileStamp?
    let authorizedFolder: String?

    var managedFile: ReaderClosedFile? {
        if case .managed(let file) = location { return file }
        return nil
    }
}

extension ReaderPendingChange {
    func scope() throws -> ReaderBookGeneration? {
        switch kind {
        case .collection, .bookClosure, .noteRevision, .noteGitCommit, .noteAttachment, .noteLifecycle, .noteRevisionRetirement,
             .notebook, .notePlacement, .noteTag, .noteTagLink, .notePin:
            return nil
        case .aiTurn, .aiClosure:
            return try aiHistorySource()?.bookScope
        case .book:
            let fields = try payload.map { try JSONDecoder().decode(ScopeFields.self, from: $0) }
            return .init(bookID: id, number: fields?.libraryGeneration ?? 0)
        case .membership, .bookmark, .pdfMark, .textMark, .pdfRevision, .epubRevision:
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
