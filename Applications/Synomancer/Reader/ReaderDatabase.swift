import Darwin
import Foundation
import SQLite3

enum ReaderRecordKind: String, Codable, Sendable {
    case book, collection, membership, bookmark, pdfMark, textMark, pdfRevision, epubRevision, bookClosure
    case aiTurn, aiClosure
    case noteRevision, noteGitCommit, noteAttachment, noteLifecycle, noteRevisionRetirement
    case notebook, notePlacement, noteTag, noteTagLink, notePin

    var isFileRevision: Bool { self == .pdfRevision || self == .epubRevision }
    var tracksCollectionLifecycle: Bool { self == .collection || self == .membership }
    var isAIHistory: Bool { self == .aiTurn || self == .aiClosure }
    var isNoteTagOrPin: Bool { self == .noteTag || self == .noteTagLink || self == .notePin }
    var isNoteOrganization: Bool {
        self == .notebook || self == .notePlacement || isNoteTagOrPin || self == .noteAttachment
            || self == .noteLifecycle || self == .noteRevisionRetirement
    }
}

enum ReaderCloudChangeBatch: Int32, Sendable {
    case all, catalog, revisions
}

struct ReaderPendingChange: Equatable, Sendable {
    let kind: ReaderRecordKind
    let id: String
    let version: String
    let payload: Data?
}

struct ReaderCloudUpload: Sendable {
    let systemFields: Data?
    let publishedRevisionFile: ReaderFileIdentity?
}

final class ReaderDatabase {
    private static let busyTimeoutMilliseconds: Int32 = 5_000
    private let connection: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var searchSchemaReady = false

    init(url: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            if result == SQLITE_FULL { throw ReaderFailure.insufficientStorage }
            throw ReaderFailure.storage(String(appLocalized: "Could not open the book library."))
        }
        connection = handle
        try enableWAL()
        sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds)
        try execute("PRAGMA synchronous = FULL")
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_records (
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                payload BLOB NOT NULL,
                PRIMARY KEY (kind, id)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_local_books (
                book_id TEXT PRIMARY KEY NOT NULL
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_note_link_index (
                note TEXT PRIMARY KEY NOT NULL,
                revision TEXT NOT NULL,
                digest BLOB NOT NULL,
                format INTEGER NOT NULL,
                payload BLOB NOT NULL
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_outbox (
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                version TEXT NOT NULL,
                PRIMARY KEY (kind, id)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_cloud_base (
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                version TEXT NOT NULL,
                system_fields BLOB NOT NULL,
                PRIMARY KEY (kind, id)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_cloud_state (
                account TEXT PRIMARY KEY,
                checkpoint BLOB NOT NULL
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_cloud_values (
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                payload BLOB,
                PRIMARY KEY (kind, id)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_cloud_submissions (
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                version TEXT NOT NULL,
                base_version TEXT NOT NULL,
                PRIMARY KEY (kind, id, version)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_cloud_inbox (
                sequence INTEGER PRIMARY KEY,
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                version TEXT NOT NULL,
                payload BLOB,
                system_fields BLOB NOT NULL,
                UNIQUE (kind, id, version)
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_web_appearance (
                book_id TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_book_closures (
                book_id TEXT NOT NULL,
                generation INTEGER NOT NULL,
                PRIMARY KEY (book_id, generation)
            );
            CREATE TABLE IF NOT EXISTS reader_recovered_marks (
                book_id TEXT NOT NULL,
                generation INTEGER NOT NULL,
                kind TEXT NOT NULL,
                id TEXT NOT NULL,
                payload BLOB NOT NULL,
                PRIMARY KEY (book_id, generation, kind, id)
            );
            CREATE TABLE IF NOT EXISTS reader_recovered_book_titles (
                book_id TEXT NOT NULL,
                generation INTEGER NOT NULL,
                title TEXT NOT NULL,
                PRIMARY KEY (book_id, generation)
            );
            CREATE TABLE IF NOT EXISTS reader_closed_files (
                kind TEXT NOT NULL,
                filename TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                PRIMARY KEY (kind, filename)
            );
            CREATE TABLE IF NOT EXISTS reader_book_trash_files (
                id INTEGER PRIMARY KEY,
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_book_trash_claims (
                fingerprint TEXT PRIMARY KEY NOT NULL,
                pid INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_cloud_asset_cleanup (
                book_id TEXT NOT NULL,
                generation INTEGER NOT NULL,
                PRIMARY KEY (book_id, generation)
            );
            CREATE TABLE IF NOT EXISTS reader_legacy_cloud_assets (
                book_id TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                length INTEGER NOT NULL,
                retry_after REAL NOT NULL DEFAULT 0,
                PRIMARY KEY (book_id, fingerprint)
            );
            CREATE TABLE IF NOT EXISTS reader_pending_pdf_edits (
                book_id TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_pdf_recognition (
                fingerprint TEXT NOT NULL,
                page_id TEXT NOT NULL,
                payload BLOB NOT NULL,
                PRIMARY KEY (fingerprint, page_id)
            );
            CREATE TABLE IF NOT EXISTS reader_pdf_recognition_requests (
                fingerprint TEXT NOT NULL,
                page_id TEXT NOT NULL,
                profile TEXT NOT NULL,
                region TEXT NOT NULL,
                payload BLOB NOT NULL,
                PRIMARY KEY (fingerprint, profile, page_id, region)
            );
            CREATE TABLE IF NOT EXISTS reader_github_notes (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_github_checkpoints (
                repository TEXT PRIMARY KEY NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_markdown_folder (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                bookmark BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_work_directory (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                bookmark BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_icloud_book_directory (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                bookmark BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_markdown_files (
                note_id TEXT PRIMARY KEY NOT NULL,
                revision_id TEXT,
                pending_revision_id TEXT
            );
            CREATE TABLE IF NOT EXISTS reader_book_folder (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                bookmark BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_book_locations (
                id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL UNIQUE COLLATE NOCASE, bookmark BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_read_only_book_locations (
                id TEXT PRIMARY KEY NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_external_book_locations (
                id TEXT PRIMARY KEY NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_inbox_config (
                id INTEGER PRIMARY KEY CHECK (id = 1)
            );
            CREATE TABLE IF NOT EXISTS reader_inbox_imports (
                fingerprint TEXT PRIMARY KEY, operation TEXT NOT NULL, filename TEXT NOT NULL, target TEXT
            );
            CREATE TABLE IF NOT EXISTS reader_located_revisions (
                scope TEXT NOT NULL, revision TEXT NOT NULL, location TEXT NOT NULL, path TEXT NOT NULL,
                PRIMARY KEY (scope, revision)
            );
            CREATE TABLE IF NOT EXISTS reader_book_migrations (
                scope TEXT PRIMARY KEY NOT NULL, category TEXT NOT NULL, payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_inbox_moves (
                fingerprint TEXT PRIMARY KEY NOT NULL, category TEXT NOT NULL, payload BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_book_folder_files (
                book_id TEXT NOT NULL,
                generation INTEGER NOT NULL,
                relative_path TEXT NOT NULL UNIQUE,
                PRIMARY KEY (book_id, generation)
            );
            CREATE TABLE IF NOT EXISTS reader_workflow_collections (
                id TEXT PRIMARY KEY NOT NULL,
                definition BLOB NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_workflow_members (
                collection_id TEXT NOT NULL,
                member_key TEXT NOT NULL,
                position INTEGER NOT NULL,
                PRIMARY KEY (collection_id, member_key),
                UNIQUE (collection_id, position)
            );
            CREATE TABLE IF NOT EXISTS reader_inbox_results (
                operation TEXT PRIMARY KEY NOT NULL,
                source_note TEXT NOT NULL,
                target_note TEXT NOT NULL,
                request_digest BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS reader_inbox_results_by_source ON reader_inbox_results(source_note);
            CREATE TABLE IF NOT EXISTS reader_note_inbox (
                operation TEXT PRIMARY KEY NOT NULL,
                note_id TEXT UNIQUE NOT NULL,
                captured REAL NOT NULL,
                origin TEXT NOT NULL,
                processed INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS reader_direct_merges (
                operation TEXT PRIMARY KEY NOT NULL
            );
            CREATE TABLE IF NOT EXISTS reader_position_clock (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                device_id TEXT NOT NULL,
                sequence INTEGER NOT NULL
            );
            """)
    }

    deinit { sqlite3_close(connection) }

    struct InboxItem: Sendable {
        enum Origin: String, Sendable, CaseIterable {
            case reading, fleeting, existing
        }
        let operation: UUID
        let captured: Date
        let origin: Origin
        let processed: Bool
        let latestResult: UUID?
    }

    func inboxResult(_ operation: UUID, digest: Data) throws -> UUID? {
        try withStatement("SELECT target_note, request_digest FROM reader_inbox_results WHERE operation = ?") {
            try bind(operation.uuidString, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let target = text($0, 0).flatMap(UUID.init(uuidString:)),
                      data($0, 1) == digest else { throw ReaderFailure.invalidCloudData }
                return target
            default: throw failure
            }
        }
    }

    func finishInboxItem(_ note: UUID, target: UUID, operation: UUID, digest: Data) throws {
        try withStatement("INSERT INTO reader_inbox_results(operation, source_note, target_note, request_digest) VALUES (?, ?, ?, ?)") {
            try bind(operation.uuidString, at: 1, $0)
            try bind(note.uuidString, at: 2, $0)
            try bind(target.uuidString, at: 3, $0)
            try bind(digest, at: 4, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
        try setInboxProcessed(true, note: note)
    }

    func noteInbox() throws -> [UUID: InboxItem] {
        try withStatement("""
            SELECT operation, note_id, captured, origin, processed,
                   (SELECT target_note FROM reader_inbox_results WHERE source_note = note_id ORDER BY rowid DESC LIMIT 1)
            FROM reader_note_inbox
            """) { statement in
            var result = [UUID: InboxItem]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return result
                case SQLITE_ROW:
                    guard let operation = text(statement, 0).flatMap(UUID.init(uuidString:)),
                          let note = text(statement, 1).flatMap(UUID.init(uuidString:)),
                          let origin = text(statement, 3).flatMap(InboxItem.Origin.init(rawValue:)) else { throw failure }
                    result[note] = .init(operation: operation,
                                         captured: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                                         origin: origin, processed: sqlite3_column_int(statement, 4) != 0,
                                         latestResult: text(statement, 5).flatMap(UUID.init(uuidString:)))
                default: throw failure
                }
            }
        }
    }

    func registerCapture(_ operation: UUID, note: UUID, origin: InboxItem.Origin) throws {
        try withStatement("INSERT INTO reader_note_inbox(operation, note_id, captured, origin) VALUES (?, ?, ?, ?)") {
            try bind(operation.uuidString, at: 1, $0)
            try bind(note.uuidString, at: 2, $0)
            guard sqlite3_bind_double($0, 3, Date.now.timeIntervalSince1970) == SQLITE_OK else { throw failure }
            try bind(origin.rawValue, at: 4, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func setInboxProcessed(_ processed: Bool, note: UUID) throws {
        try withStatement("UPDATE reader_note_inbox SET processed = ? WHERE note_id = ?") {
            guard sqlite3_bind_int($0, 1, processed ? 1 : 0) == SQLITE_OK else { throw failure }
            try bind(note.uuidString, at: 2, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func mergedDirectHistory(_ operation: String) throws -> Bool {
        try withStatement("SELECT 1 FROM reader_direct_merges WHERE operation = ?") {
            try bind(operation, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func recordDirectMerge(_ operation: String) throws {
        try withStatement("INSERT INTO reader_direct_merges VALUES (?)") {
            try bind(operation, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func githubBinding() throws -> ReaderGitHubBinding? {
        try withStatement("SELECT payload FROM reader_github_notes WHERE id = 1") {
            switch sqlite3_step($0) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let payload = data($0, 0) else { throw failure }
                return try JSONDecoder().decode(ReaderGitHubBinding.self, from: payload)
            default: throw failure
            }
        }
    }

    func saveGitHubBinding(_ binding: ReaderGitHubBinding?) throws {
        guard let binding else { try execute("DELETE FROM reader_github_notes"); return }
        try withStatement("INSERT OR REPLACE INTO reader_github_notes (id, payload) VALUES (1, ?)") {
            try bind(JSONEncoder().encode(binding), at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func gitHubCheckpoint(for key: String) throws -> [UUID: ReaderGitHubCheckpoint] {
        try withStatement("SELECT payload FROM reader_github_checkpoints WHERE repository = ?") {
            try bind(key, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_DONE: return [:]
            case SQLITE_ROW:
                guard let payload = data($0, 0) else { throw failure }
                return try JSONDecoder().decode([UUID: ReaderGitHubCheckpoint].self, from: payload)
            default: throw failure
            }
        }
    }

    func saveGitHubCheckpoint(_ state: [UUID: ReaderGitHubCheckpoint], for key: String) throws {
        try withStatement("INSERT OR REPLACE INTO reader_github_checkpoints (repository, payload) VALUES (?, ?)") {
            try bind(key, at: 1, $0)
            try bind(JSONEncoder().encode(state), at: 2, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func markdownFolderBookmark() throws -> Data? {
        try withStatement("SELECT bookmark FROM reader_markdown_folder WHERE id = 1") {
            switch sqlite3_step($0) {
            case SQLITE_ROW: return data($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func workDirectoryBookmark() throws -> Data? {
        try withStatement("SELECT bookmark FROM reader_work_directory WHERE id = 1") {
            switch sqlite3_step($0) {
            case SQLITE_ROW: return data($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func iCloudBookDirectoryBookmark() throws -> Data? {
        try withStatement("SELECT bookmark FROM reader_icloud_book_directory WHERE id = 1") {
            switch sqlite3_step($0) {
            case SQLITE_ROW: return data($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func setICloudBookDirectory(_ directory: Data, books: Data) throws {
        try transaction {
            for (table, bookmark) in [("reader_icloud_book_directory", directory), ("reader_book_folder", books)] {
                try withStatement("INSERT OR REPLACE INTO \(table) (id, bookmark) VALUES (1, ?)") {
                    try bind(bookmark, at: 1, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            }
            try execute("INSERT OR IGNORE INTO reader_inbox_config VALUES (1)")
        }
    }

    func setWorkDirectory(_ root: Data, books: Data?, notes: Data, categories: [String: Data],
                          preserveNoteFiles: Bool, validate: () throws -> Void) throws {
        try transaction {
            try validate()
            var bookmarks = [("reader_work_directory", root), ("reader_markdown_folder", notes)]
            if let books { bookmarks.append(("reader_book_folder", books)) }
            for (table, bookmark) in bookmarks {
                try withStatement("INSERT OR REPLACE INTO \(table) (id, bookmark) VALUES (1, ?)") {
                    try bind(bookmark, at: 1, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            }
            for (id, bookmark) in categories {
                try withStatement("UPDATE reader_book_locations SET bookmark = ? WHERE id = ?") {
                    try bind(bookmark, at: 1, $0)
                    try bind(id, at: 2, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            }
            if books != nil { try execute("INSERT OR IGNORE INTO reader_inbox_config VALUES (1)") }
            if !preserveNoteFiles { try execute("DELETE FROM reader_markdown_files") }
        }
    }

    func workBookPaths(at location: String) throws -> Set<String> {
        var paths = Set<String>()
        for key in try bookFolderOwners().keys {
            let reference = try ReaderBookFolder.Reference(key: key)
            if reference.location == location { paths.insert(reference.path) }
        }
        try withStatement("SELECT path FROM reader_located_revisions WHERE location=?") {
            try bind(location, at: 1, $0)
            var result = sqlite3_step($0)
            while result == SQLITE_ROW {
                guard let path = text($0, 0) else { throw failure }
                paths.insert(path)
                result = sqlite3_step($0)
            }
            guard result == SQLITE_DONE else { throw failure }
        }
        try withStatement("SELECT payload FROM reader_book_migrations WHERE category=?") {
            try bind(location, at: 1, $0)
            var result = sqlite3_step($0)
            while result == SQLITE_ROW {
                guard let payload = data($0, 0) else { throw failure }
                let migration = try JSONDecoder().decode(ReaderBookFolder.Migration.self, from: payload)
                guard migration.completed else { throw ReaderBookFolder.Failure.unavailable }
                paths.formUnion(migration.revisions.values)
                result = sqlite3_step($0)
            }
            guard result == SQLITE_DONE else { throw failure }
        }
        return paths
    }

    func setMarkdownFolderBookmark(_ bookmark: Data?, keepFiles: Bool) throws {
        try transaction {
            if !keepFiles { try execute("DELETE FROM reader_markdown_files") }
            if let bookmark {
                try withStatement("INSERT OR REPLACE INTO reader_markdown_folder (id, bookmark) VALUES (1, ?)") {
                    try bind(bookmark, at: 1, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            } else {
                try execute("DELETE FROM reader_markdown_folder")
            }
        }
    }

    func markdownFileState(_ noteID: UUID) throws -> ReaderMarkdownWorkspace.FileState {
        try withStatement("SELECT revision_id, pending_revision_id FROM reader_markdown_files WHERE note_id = ?") {
            try bind(noteID.uuidString, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return .init(revision: text($0, 0), pending: text($0, 1))
            case SQLITE_DONE: return .init()
            default: throw failure
            }
        }
    }

    func categoryLocations() throws -> [ReaderBookFolder.Location] {
        try withStatement("""
            SELECT locations.id, name, bookmark, sources.id IS NULL,
                   sources.id IS NOT NULL OR external.id IS NOT NULL
            FROM reader_book_locations AS locations
            LEFT JOIN reader_read_only_book_locations AS sources ON sources.id = locations.id
            LEFT JOIN reader_external_book_locations AS external ON external.id = locations.id
            ORDER BY name
            """) { statement in
            var result = [ReaderBookFolder.Location]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let id = text(statement, 0), let name = text(statement, 1),
                          let bookmark = data(statement, 2) else { throw failure }
                    result.append(.init(id: id, name: name, bookmark: bookmark,
                                        writable: sqlite3_column_int(statement, 3) != 0,
                                        isExternalSource: sqlite3_column_int(statement, 4) != 0))
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    func addCategory(_ name: String, bookmark: Data, writable: Bool, external: Bool = false) throws {
        let id = UUID().uuidString
        try transaction {
            try withStatement("INSERT INTO reader_book_locations VALUES (?, ?, ?)") {
                try bind(id, at: 1, $0)
                try bind(name, at: 2, $0)
                try bind(bookmark, at: 3, $0)
                guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
            if !writable {
                try withStatement("INSERT INTO reader_read_only_book_locations VALUES (?)") {
                    try bind(id, at: 1, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            }
            if external { try markExternalBookSource(id) }
        }
    }

    func authorizeExternalBookSource(_ source: ReaderBookFolder.Location, bookmark: Data) throws {
        try transaction {
            guard source.isExternalSource, try categoryLocations().contains(source) else {
                throw ReaderBookFolder.Failure.unavailable
            }
            try withStatement("UPDATE reader_book_locations SET bookmark = ? WHERE id = ?") {
                try bind(bookmark, at: 1, $0)
                try bind(source.id, at: 2, $0)
                guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
            try markExternalBookSource(source.id)
            try withStatement("DELETE FROM reader_read_only_book_locations WHERE id = ?") {
                try bind(source.id, at: 1, $0)
                guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
        }
    }

    private func markExternalBookSource(_ id: String) throws {
        try withStatement("INSERT OR IGNORE INTO reader_external_book_locations VALUES (?)") {
            try bind(id, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func removeCategory(_ id: UUID) throws {
        try transaction {
            for sql in ["DELETE FROM reader_read_only_book_locations WHERE id=?",
                        "DELETE FROM reader_external_book_locations WHERE id=?",
                        "DELETE FROM reader_book_locations WHERE id=?",
                        "DELETE FROM reader_inbox_moves WHERE category=?",
                        "DELETE FROM reader_book_migrations WHERE category=?",
                        "DELETE FROM reader_located_revisions WHERE location=?",
                        "DELETE FROM reader_book_folder_files WHERE relative_path LIKE '/' || ? || '/%'",
                        "DELETE FROM reader_inbox_imports WHERE target LIKE '/' || ? || '/%'"] {
                try withStatement(sql) {
                    try bind(id.uuidString, at: 1, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            }
        }
    }

    func bookFolderBookmark(_ location: String = "") throws -> Data? {
        if location == ReaderBookFolder.home || location == ReaderBookFolder.localInbox { return try workDirectoryBookmark() }
        if !location.isEmpty { return try categoryLocations().first { $0.id == location }?.bookmark }
        return try withStatement("SELECT bookmark FROM reader_book_folder WHERE id = 1") {
            switch sqlite3_step($0) {
            case SQLITE_ROW: return data($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func inboxEnabled() throws -> Bool {
        try withStatement("SELECT id FROM reader_inbox_config WHERE id=1") {
            switch sqlite3_step($0) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func locatedRevision(_ id: String, scope: ReaderBookGeneration) throws -> ReaderBookFolder.Reference? {
        try withStatement("SELECT location,path FROM reader_located_revisions WHERE scope=? AND revision=?") {
            try bind(scope.key, at: 1, $0)
            try bind(id, at: 2, $0)
            switch sqlite3_step($0) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let location = text($0, 0), let path = text($0, 1) else { throw failure }
                return .init(location, path)
            default: throw failure
            }
        }
    }

    func locateRevision(_ id: String, scope: ReaderBookGeneration, reference: ReaderBookFolder.Reference) throws {
        try withStatement("INSERT OR REPLACE INTO reader_located_revisions VALUES (?, ?, ?, ?)") {
            try bind(scope.key, at: 1, $0)
            try bind(id, at: 2, $0)
            try bind(reference.location, at: 3, $0)
            try bind(reference.path, at: 4, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func hasRevisionFileBinding(_ reference: ReaderBookFolder.Reference) throws -> Bool {
        try withStatement("""
            SELECT 1 FROM reader_located_revisions AS binding
            JOIN reader_records AS revision ON revision.id = binding.revision
            WHERE binding.location = ? AND binding.path = ? AND revision.kind IN ('pdfRevision', 'epubRevision')
            LIMIT 1
            """) { statement in
            try bind(reference.location, at: 1, statement)
            try bind(reference.path, at: 2, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func migration(_ scope: ReaderBookGeneration) throws -> ReaderBookFolder.Migration? {
        try withStatement("SELECT payload FROM reader_book_migrations WHERE scope=?") {
            try bind(scope.key, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let payload = data($0, 0) else { throw failure }
                return try JSONDecoder().decode(ReaderBookFolder.Migration.self, from: payload)
            default: throw failure
            }
        }
    }

    func saveMigration(_ value: ReaderBookFolder.Migration, for scope: ReaderBookGeneration) throws {
        try withStatement("INSERT OR REPLACE INTO reader_book_migrations VALUES (?, ?, ?)") {
            try bind(scope.key, at: 1, $0)
            try bind(value.category, at: 2, $0)
            try bind(JSONEncoder().encode(value), at: 3, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func pendingMoves() throws -> [ReaderBookFolder.Move] {
        try withStatement("SELECT payload FROM reader_inbox_moves") { statement in
            var result = [ReaderBookFolder.Move]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let payload = data(statement, 0) else { throw failure }
                    result.append(try JSONDecoder().decode(ReaderBookFolder.Move.self, from: payload))
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    func planMove(_ move: ReaderBookFolder.Move) throws {
        try withStatement("INSERT OR REPLACE INTO reader_inbox_moves VALUES (?, ?, ?)") {
            try bind(move.scope.bookID, at: 1, $0)
            try bind(move.category, at: 2, $0)
            try bind(JSONEncoder().encode(move), at: 3, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func finishMove(_ move: ReaderBookFolder.Move) throws {
        try withStatement("DELETE FROM reader_inbox_moves WHERE fingerprint=?") {
            try bind(move.scope.bookID, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func beginInboxImport(_ fingerprint: String, filename: String) throws -> (UUID, String) {
        try transaction {
            try withStatement("INSERT OR IGNORE INTO reader_inbox_imports(fingerprint,operation,filename) VALUES (?, ?, ?)") {
                try bind(fingerprint, at: 1, $0)
                try bind(UUID().uuidString, at: 2, $0)
                try bind(filename, at: 3, $0)
                guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
            return try withStatement("SELECT operation, filename FROM reader_inbox_imports WHERE fingerprint=?") {
                try bind(fingerprint, at: 1, $0)
                guard sqlite3_step($0) == SQLITE_ROW, let id = text($0, 0).flatMap(UUID.init(uuidString:)),
                      let name = text($0, 1) else { throw failure }
                return (id, name)
            }
        }
    }

    func planInboxTarget(_ path: String, fingerprint: String, operation: UUID) throws {
        try withStatement("UPDATE reader_inbox_imports SET target=? WHERE fingerprint=? AND operation=?") {
            try bind(path, at: 1, $0)
            try bind(fingerprint, at: 2, $0)
            try bind(operation.uuidString, at: 3, $0)
            guard sqlite3_step($0) == SQLITE_DONE, sqlite3_changes(connection) == 1 else { throw failure }
        }
    }

    func inboxPaths(pending: Bool) throws -> [String: String] {
        let sql = pending ? "SELECT target, fingerprint FROM reader_inbox_imports WHERE target IS NOT NULL" :
            "SELECT relative_path, book_id FROM reader_book_folder_files"
        return try withStatement(sql) { statement in
            var result = [String: String]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let path = text(statement, 0), let id = text(statement, 1) else { throw failure }
                    result[path] = id
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    func finishInboxImport(_ fingerprint: String) throws {
        try withStatement("DELETE FROM reader_inbox_imports WHERE fingerprint=?") {
            try bind(fingerprint, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    // Renew only the grant. Folder paths, revisions and pending operations stay intact.
    func renewShelfBookmark(_ bookmark: Data, writable: Bool) throws {
        try withStatement("UPDATE reader_book_folder SET bookmark = ? WHERE id = 1") {
            try bind(bookmark, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
        if writable { try execute("INSERT INTO reader_inbox_config VALUES (1)") }
    }

    func setBookFolderBookmark(_ bookmark: Data?, keepFiles: Bool, writable: Bool = false) throws {
        try transaction {
            try execute("DELETE FROM reader_icloud_book_directory")
            try execute("DELETE FROM reader_inbox_config")
            if writable && bookmark != nil { try execute("INSERT INTO reader_inbox_config VALUES (1)") }
            if !keepFiles { try execute("DELETE FROM reader_located_revisions WHERE location=''") }
            if !keepFiles { try execute("DELETE FROM reader_book_migrations WHERE category=''") }
            if !keepFiles || !writable { try execute("DELETE FROM reader_inbox_moves") }
            if !keepFiles || !writable { try execute("DELETE FROM reader_inbox_imports WHERE target IS NULL OR target NOT LIKE '/%'") }
            if !keepFiles { try execute("DELETE FROM reader_book_folder_files WHERE relative_path NOT LIKE '/%'") }
            if let bookmark {
                try withStatement("INSERT OR REPLACE INTO reader_book_folder (id, bookmark) VALUES (1, ?)") {
                    try bind(bookmark, at: 1, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
            } else {
                try execute("DELETE FROM reader_book_folder")
            }
        }
    }

    // Local, disposable metadata. Keep it outside reader_records and the sync outbox.
    private var verificationSchemaReady = false

    private func prepareVerificationCache() throws {
        guard !verificationSchemaReady else { return }
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_verified_files (
                path TEXT PRIMARY KEY NOT NULL,
                stamp BLOB NOT NULL,
                verified_at INTEGER NOT NULL
            )
            """)
        verificationSchemaReady = true
    }

    func verificationStamp(for path: String) throws -> Data? {
        try prepareVerificationCache()
        return try withStatement("SELECT stamp FROM reader_verified_files WHERE path = ?1") { statement in
            try bind(path, at: 1, statement)
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            return data(statement, 0)
        }
    }

    func saveVerificationStamp(_ stamp: Data?, for path: String) throws {
        try prepareVerificationCache()
        let sql = stamp == nil ? "DELETE FROM reader_verified_files WHERE path = ?1" :
            "INSERT OR REPLACE INTO reader_verified_files(path, stamp, verified_at) VALUES (?1, ?2, unixepoch())"
        try withStatement(sql) { statement in
            try bind(path, at: 1, statement)
            if let stamp { try bind(stamp, at: 2, statement) }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func bookFolderPath(for scope: ReaderBookGeneration) throws -> String? {
        try withStatement("SELECT relative_path FROM reader_book_folder_files WHERE book_id = ? AND generation = ?") {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK else { throw failure }
            switch sqlite3_step($0) {
            case SQLITE_ROW: return text($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func bookFolderGenerations() throws -> Set<ReaderBookGeneration> {
        try withStatement("SELECT book_id, generation FROM reader_book_folder_files") { statement in
            var result: Set<ReaderBookGeneration> = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let id = text(statement, 0) else { throw failure }
                    result.insert(.init(bookID: id, number: Int(sqlite3_column_int64(statement, 1))))
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    func bookFolderOwners() throws -> [String: ReaderBookGeneration] {
        try withStatement("SELECT relative_path, book_id, generation FROM reader_book_folder_files") { statement in
            var result: [String: ReaderBookGeneration] = [:]
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let path = text(statement, 0), let id = text(statement, 1) else { throw failure }
                    result[path] = .init(bookID: id, number: Int(sqlite3_column_int64(statement, 2)))
                case SQLITE_DONE: return result
                default: throw failure
                }
            }
        }
    }

    // An unrelated book may already own this path, even when its file has gone missing.
    func restoreBookFolderPath(_ path: String, for scope: ReaderBookGeneration) throws {
        try withStatement("""
            INSERT INTO reader_book_folder_files (book_id, generation, relative_path) VALUES (?, ?, ?)
            ON CONFLICT(book_id, generation) DO UPDATE SET relative_path = excluded.relative_path
            """) {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK else { throw failure }
            try bind(path, at: 3, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func saveBookFolderPath(_ path: String, for scope: ReaderBookGeneration, insertOnly: Bool = false) throws {
        let insert = insertOnly ? "INSERT" : "INSERT OR REPLACE"
        try withStatement("\(insert) INTO reader_book_folder_files (book_id, generation, relative_path) VALUES (?, ?, ?)") {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK else { throw failure }
            try bind(path, at: 3, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func saveMarkdownFileState(_ state: ReaderMarkdownWorkspace.FileState, for noteID: UUID) throws {
        try withStatement("""
            INSERT INTO reader_markdown_files (note_id, revision_id, pending_revision_id) VALUES (?, ?, ?)
            ON CONFLICT (note_id) DO UPDATE SET
                revision_id = excluded.revision_id, pending_revision_id = excluded.pending_revision_id
            """) {
            try bind(noteID.uuidString, at: 1, $0)
            if let revision = state.revision { try bind(revision, at: 2, $0) }
            else if sqlite3_bind_null($0, 2) != SQLITE_OK { throw failure }
            if let pending = state.pending { try bind(pending, at: 3, $0) }
            else if sqlite3_bind_null($0, 3) != SQLITE_OK { throw failure }
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func nextPositionVersion(observing versions: [String: Int64], known: [ReaderPositionVersion])
        throws -> ReaderPositionVersion {
        let current = try withStatement("SELECT device_id, sequence FROM reader_position_clock WHERE id = 1") {
            statement -> ReaderPositionVersion? in
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let deviceID = text(statement, 0) else { throw failure }
                return .init(deviceID: deviceID, sequence: sqlite3_column_int64(statement, 1))
            default: throw failure
            }
        }
        let deviceID = current?.deviceID ?? UUID().uuidString
        let saved = known.lazy.filter { $0.deviceID == deviceID }.map(\.sequence).max() ?? 0
        let previous = max(current?.sequence ?? 0, versions[deviceID, default: 0], saved)
        guard previous < Int64.max else { throw ReaderFailure.invalidCloudData }
        let version = ReaderPositionVersion(deviceID: deviceID, sequence: previous + 1)
        try withStatement("""
            INSERT INTO reader_position_clock (id, device_id, sequence) VALUES (1, ?1, ?2)
            ON CONFLICT(id) DO UPDATE SET sequence = excluded.sequence
            """) { statement in
            try bind(version.deviceID, at: 1, statement)
            guard sqlite3_bind_int64(statement, 2, version.sequence) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        return version
    }

    func hasPDFRecognition(_ fingerprint: String) throws -> Bool {
        try withStatement("SELECT 1 FROM reader_pdf_recognition WHERE fingerprint = ?1 LIMIT 1") { statement in
            try bind(fingerprint, at: 1, statement)
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return false
            case SQLITE_ROW: return true
            default: throw failure
            }
        }
    }

    func pdfRecognition(_ fingerprint: String) throws -> [String: [ReaderPDFRecognizedLine]] {
        try withStatement("SELECT page_id, payload FROM reader_pdf_recognition WHERE fingerprint = ?1") { statement in
            try bind(fingerprint, at: 1, statement)
            let decoder = JSONDecoder()
            var pages: [String: [ReaderPDFRecognizedLine]] = [:]
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return pages
                case SQLITE_ROW:
                    guard let pageID = text(statement, 0), let payload = data(statement, 1) else { throw failure }
                    pages[pageID] = try decoder.decode([ReaderPDFRecognizedLine].self, from: payload)
                default: throw failure
                }
            }
        }
    }

    func pdfRecognitionPage(_ pageID: String, fingerprint: String) throws -> [ReaderPDFRecognizedLine] {
        try withStatement("""
            SELECT payload FROM reader_pdf_recognition WHERE fingerprint = ?1 AND page_id = ?2
            """) { statement in
            try bind(fingerprint, at: 1, statement)
            try bind(pageID, at: 2, statement)
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return []
            case SQLITE_ROW:
                guard let payload = data(statement, 0) else { throw failure }
                return try JSONDecoder().decode([ReaderPDFRecognizedLine].self, from: payload)
            default: throw failure
            }
        }
    }

    func writePDFRecognitionPage(_ lines: [ReaderPDFRecognizedLine], pageID: String, fingerprint: String) throws {
        try withStatement("""
            INSERT INTO reader_pdf_recognition (fingerprint, page_id, payload) VALUES (?1, ?2, ?3)
            ON CONFLICT(fingerprint, page_id) DO UPDATE SET payload = excluded.payload
            """) { statement in
            try bind(fingerprint, at: 1, statement)
            try bind(pageID, at: 2, statement)
            try bind(JSONEncoder().encode(lines), at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func pdfRecognitionSnapshot(_ fingerprint: String, profile: ReaderPDFRecognitionProfile, pageID: String?)
        throws -> (pages: [String: [ReaderPDFRecognizedLine]], completed: Set<String>) {
        let profiles = [profile] + profile.fallbacks
        let priorities = profiles.indices.map { "(?\($0 + 2), \($0))" }.joined(separator: ", ")
        let pageParameter = Int32(profiles.count + 2)
        let pageFilter = pageID == nil ? "" : "AND result.page_id = ?\(pageParameter)"
        return try withStatement("""
            WITH profiles(identifier, priority) AS (VALUES \(priorities))
            SELECT result.page_id, result.payload, result.region = '' AND active.priority = 0
            FROM reader_pdf_recognition_requests result
            JOIN profiles active ON active.identifier = result.profile
            WHERE result.fingerprint = ?1 \(pageFilter) AND NOT EXISTS (
                SELECT 1 FROM reader_pdf_recognition_requests refreshed
                JOIN profiles newer ON newer.identifier = refreshed.profile
                WHERE refreshed.fingerprint = result.fingerprint
                  AND refreshed.page_id = result.page_id AND refreshed.region = result.region
                  AND newer.priority < active.priority
            )
            ORDER BY result.page_id, result.region
            """) { statement in
            try bind(fingerprint, at: 1, statement)
            for (index, candidate) in profiles.enumerated() {
                try bind(candidate.cacheIdentifier, at: Int32(index + 2), statement)
            }
            if let pageID { try bind(pageID, at: pageParameter, statement) }
            let decoder = JSONDecoder()
            var pages: [String: [ReaderPDFRecognizedLine]] = [:]
            var completed: Set<String> = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return (pages, completed)
                case SQLITE_ROW:
                    guard let page = text(statement, 0), let payload = data(statement, 1) else { throw failure }
                    if sqlite3_column_int(statement, 2) != 0 { completed.insert(page) }
                    let lines = try decoder.decode([ReaderPDFRecognizedLine].self, from: payload)
                    if !lines.isEmpty { pages[page] = ReaderPDFRecognition.merge(pages[page] ?? [], adding: lines) }
                default: throw failure
                }
            }
        }
    }

    func pdfRecognitionResult(_ key: ReaderPDFRecognitionCacheKey) throws -> [ReaderPDFRecognizedLine]? {
        try withStatement("""
            SELECT payload FROM reader_pdf_recognition_requests
            WHERE fingerprint = ?1 AND profile = ?2 AND page_id = ?3 AND region = ?4
            """) { statement in
            try bindPDFRecognitionKey(key, statement)
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let payload = data(statement, 0) else { throw failure }
                return try JSONDecoder().decode([ReaderPDFRecognizedLine].self, from: payload)
            default: throw failure
            }
        }
    }

    func writePDFRecognitionResult(_ lines: [ReaderPDFRecognizedLine], key: ReaderPDFRecognitionCacheKey) throws {
        try withStatement("""
            INSERT INTO reader_pdf_recognition_requests (fingerprint, profile, page_id, region, payload)
            VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(fingerprint, profile, page_id, region) DO UPDATE SET payload = excluded.payload
            """) { statement in
            try bindPDFRecognitionKey(key, statement)
            try bind(JSONEncoder().encode(lines), at: 5, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func bindPDFRecognitionKey(_ key: ReaderPDFRecognitionCacheKey, _ statement: OpaquePointer) throws {
        try bind(key.fingerprint, at: 1, statement)
        try bind(key.profile.cacheIdentifier, at: 2, statement)
        try bind(key.target.pageID, at: 3, statement)
        try bind(key.regionIdentifier, at: 4, statement)
    }

    private func clearPDFRecognition(_ fingerprint: String) throws {
        for table in ["reader_pdf_recognition", "reader_pdf_recognition_requests"] {
            try withStatement("DELETE FROM \(table) WHERE fingerprint = ?1") { statement in
                try bind(fingerprint, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
    }

    func webAppearance(for bookID: String) throws -> ReaderWebAppearance {
        try withStatement("SELECT payload FROM reader_web_appearance WHERE book_id = ?1") { statement in
            try bind(bookID, at: 1, statement)
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return ReaderWebAppearance()
            case SQLITE_ROW:
                guard let data = data(statement, 0) else { throw failure }
                return try JSONDecoder().decode(ReaderWebAppearance.self, from: data)
            default: throw failure
            }
        }
    }

    func saveWebAppearance(_ appearance: ReaderWebAppearance, for bookID: String) throws {
        try withStatement("""
            INSERT INTO reader_web_appearance (book_id, payload) VALUES (?1, ?2)
            ON CONFLICT(book_id) DO UPDATE SET payload = excluded.payload
            """) { statement in
            try bind(bookID, at: 1, statement)
            try bind(JSONEncoder().encode(appearance), at: 2, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func checkpointLocalWrites() throws {
        guard sqlite3_wal_checkpoint_v2(connection, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil) == SQLITE_OK
        else { throw failure }
    }

    func canEvictBook(_ id: String) throws -> Bool {
        guard try pendingVersion(kind: .book, id: id) == nil,
              try cloudSystemFields(kind: .book, id: id)?.isEmpty == false,
              let current = try read(.book, id: id, as: ReaderBook.self), current.originalFileUploaded != false,
              let payload = try recordPayload(table: "reader_cloud_values", kind: .book, id: id)
        else { return false }
        return try JSONDecoder().decode(ReaderBook.self, from: payload).originalFileUploaded != false
    }

    func uploadedReadingFiles() throws -> (books: Set<String>, revisions: Set<String>) {
        try withStatement("""
            SELECT base.kind, base.id FROM reader_cloud_base base
            LEFT JOIN reader_cloud_values value ON value.kind = base.kind AND value.id = base.id
            LEFT JOIN reader_records local ON local.kind = base.kind AND local.id = base.id
            WHERE base.kind IN ('book', 'pdfRevision', 'epubRevision') AND length(base.system_fields) > 0
              AND (base.kind = 'book' OR COALESCE(json_extract(CAST(local.payload AS TEXT), '$.folderBacked'),
                  json_extract(CAST(value.payload AS TEXT), '$.folderBacked'), 0) = 0)
              AND (base.kind IN ('pdfRevision', 'epubRevision') OR (value.payload IS NOT NULL
                AND COALESCE(json_extract(CAST(value.payload AS TEXT), '$.originalFileUploaded'), 1) != 0))
            """) { statement in
            var books = Set<String>()
            var revisions = Set<String>()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return (books, revisions)
                case SQLITE_ROW:
                    guard let kind = text(statement, 0), let id = text(statement, 1) else { throw failure }
                    if kind == ReaderRecordKind.book.rawValue { books.insert(id) }
                    else { revisions.insert(id) }
                default: throw failure
                }
            }
        }
    }

    struct ReadingFileRevision {
        let kind: ReaderRecordKind
        let id: String
        let scope: ReaderBookGeneration
        let fingerprint: String
    }

    func containsReadingRevision(fingerprint: String) throws -> Bool {
        try withStatement("""
            SELECT 1 FROM reader_records
            WHERE kind IN ('pdfRevision', 'epubRevision')
                  AND json_extract(CAST(payload AS TEXT), '$.file.fingerprint') = ?1
            LIMIT 1
            """) { statement in
            try bind(fingerprint, at: 1, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func readingFileRevisions(fingerprint: String? = nil) throws -> [ReadingFileRevision] {
        try withStatement("""
            SELECT kind, id, json_extract(CAST(payload AS TEXT), '$.bookID'),
                   COALESCE(json_extract(CAST(payload AS TEXT), '$.libraryGeneration'), 0),
                   json_extract(CAST(payload AS TEXT), '$.file.fingerprint')
            FROM reader_records WHERE kind IN ('pdfRevision', 'epubRevision')
              AND (?1 IS NULL OR json_extract(CAST(payload AS TEXT), '$.file.fingerprint') = ?1)
            ORDER BY id
            """) { statement in
            if let fingerprint { try bind(fingerprint, at: 1, statement) }
            var revisions: [ReadingFileRevision] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return revisions
                case SQLITE_ROW:
                    guard let name = text(statement, 0), let kind = ReaderRecordKind(rawValue: name),
                          let id = text(statement, 1), let bookID = text(statement, 2),
                          let hash = text(statement, 4), ReaderCloudMerge.isFingerprint(hash)
                    else { throw ReaderFailure.invalidCloudData }
                    let scope = ReaderBookGeneration(bookID: bookID, number: Int(sqlite3_column_int64(statement, 3)))
                    guard scope.isValid else { throw ReaderFailure.invalidCloudData }
                    revisions.append(.init(kind: kind, id: id, scope: scope, fingerprint: hash))
                default: throw failure
                }
            }
        }
    }

    func booksAwaitingOriginalUpload(includeUnpublished: Bool) throws -> [ReaderBook] {
        try withStatement("""
            SELECT book.payload FROM reader_records book
            LEFT JOIN reader_cloud_base base ON base.kind = book.kind AND base.id = book.id
            WHERE book.kind = 'book' AND NOT EXISTS (SELECT 1 FROM reader_local_books local WHERE local.book_id = book.id) AND (
                (length(base.system_fields) > 0
                    AND json_extract(CAST(book.payload AS TEXT), '$.originalFileUploaded') = 0)
                OR (?1 AND coalesce(length(base.system_fields), 0) = 0)
            )
            ORDER BY book.rowid
            """) { statement in
            guard sqlite3_bind_int(statement, 1, includeUnpublished ? 1 : 0) == SQLITE_OK else { throw failure }
            var books: [ReaderBook] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return books
                case SQLITE_ROW:
                    guard let payload = data(statement, 0) else { throw ReaderFailure.invalidCloudData }
                    books.append(try JSONDecoder().decode(ReaderBook.self, from: payload))
                default: throw failure
                }
            }
        }
    }

    func updateTextMark(_ id: String, note: String?, color: ReaderTextMark.Color?, style: ReaderTextMark.Style? = nil) throws {
        var fields: [String: String] = [:]
        if let note { fields["note"] = note }
        if let color { fields["color"] = color.rawValue }
        if let style { fields["style"] = style.rawValue }
        try updateTextMarkFields(id, fields)
    }

    func relocateTextMark(_ id: String, to location: ReaderLocation) throws {
        let anchor = try JSONSerialization.jsonObject(with: JSONEncoder().encode(location))
        try updateTextMarkFields(id, ["location": anchor])
    }

    private func updateTextMarkFields(_ id: String, _ updated: [String: Any]) throws {
        guard let previous = try recordPayload(table: "reader_records", kind: .textMark, id: id),
              var fields = try JSONSerialization.jsonObject(with: previous) as? [String: Any]
        else { return }
        for (key, value) in updated { fields[key] = value }
        let value = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        guard !ReaderCloudMerge.equivalent(previous, value) else { return }
        try writePayload(value, kind: .textMark, id: id)
        try recordChange(.textMark, id: id)
    }

    func transaction<Value>(_ body: () throws -> Value) throws -> Value {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    #if READER_LIBRARY_TESTS
    func preventPageGrowthForTesting() throws {
        // SQLite clamps the limit to the pages that already exist.
        try execute("PRAGMA main.max_page_count = 1")
    }
    #endif

    // Revision UUIDs occur in citations, embeds, note history and AI sources. Check encoded
    // records as well as staged records so an unapplied citation can protect its edition.
    func referencesPDFRevision(_ id: String) throws -> Bool {
        try withStatement("""
            SELECT 1 FROM (
                SELECT kind, payload FROM reader_records
                UNION ALL
                SELECT kind, payload FROM reader_cloud_inbox
            ) WHERE kind != 'pdfRevision' AND instr(lower(CAST(payload AS TEXT)), ?1) > 0
            LIMIT 1
            """) { statement in
            try bind(id.lowercased(), at: 1, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func read<Value: Decodable>(_ kind: ReaderRecordKind, as type: Value.Type) throws -> [Value] {
        try withStatement("SELECT payload FROM reader_records WHERE kind = ?") { statement in
            try bind(kind.rawValue, at: 1, statement)
            var values: [Value] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE:
                    return values
                case SQLITE_ROW:
                    let length = Int(sqlite3_column_bytes(statement, 0))
                    guard let bytes = sqlite3_column_blob(statement, 0), length > 0 else {
                        throw ReaderFailure.storage(String(appLocalized: "A library record is unreadable."))
                    }
                    values.append(try JSONDecoder().decode(type, from: Data(bytes: bytes, count: length)))
                default:
                    throw failure
                }
            }
        }
    }

    func read<Value: Decodable>(_ kind: ReaderRecordKind, id: String, as type: Value.Type) throws -> Value? {
        try recordPayload(table: "reader_records", kind: kind, id: id).map {
            try JSONDecoder().decode(type, from: $0)
        }
    }

    func save<Value: Encodable>(_ value: Value, kind: ReaderRecordKind, id: String) throws {
        var payload = try JSONEncoder().encode(value)
        if let book = value as? ReaderBook, kind == .book, book.location != nil || book.alternateLocation != nil {
            let prior = try recordPayload(table: "reader_records", kind: kind, id: id)
            payload = try ReaderCloudMerge.keepingPositionFields(in: payload, from: prior)
        }
        try savePayload(payload, kind: kind, id: id)
    }

    func savePayload(_ payload: Data, kind: ReaderRecordKind, id: String) throws {
        let scope = try ReaderPendingChange(kind: kind, id: id, version: "", payload: payload).scope()
        if let scope, try isClosed(scope) { throw ReaderFailure.missingBook }
        if kind == .noteRevision, let marker = try retiredNoteRevision(id) {
            try verifyRetiredRevision(payload, matches: marker)
            return
        }
        if kind.isAIHistory, try !acceptsAIRecord(kind: kind, id: id, payload: payload) { return }
        if kind.tracksCollectionLifecycle {
            try writeCollectionChange(payload, kind: kind, id: id)
            return
        }
        try writePayload(payload, kind: kind, id: id)
        try recordChange(kind, id: id)
        if kind == .aiClosure { try retireAIConversation(try JSONDecoder().decode(ReaderAIConversationClosure.self, from: payload)) }
    }

    func reconcileNoteAppends() throws {
        precondition(sqlite3_get_autocommit(connection) == 0)
        let byNote = Dictionary(grouping: try read(.noteRevision, as: ReaderNoteRevision.self), by: \.noteID)
        for (noteID, revisions) in byNote where revisions.contains(where: { $0.appendHistory != nil }) {
            guard try notePhase(noteID) != .retired else { continue }
            for merged in try ReaderNoteAppendGraph(revisions).newSnapshots {
                try save(merged, kind: .noteRevision, id: merged.id.uuidString)
            }
        }
    }

    func reconcileRetiredNoteRevisions() throws {
        precondition(sqlite3_get_autocommit(connection) == 0)
        let retired = try read(.noteLifecycle, as: ReaderNoteLifecycle.self).filter { $0.phase == .retired }
        guard !retired.isEmpty else { return }
        let history = Dictionary(grouping: try read(.noteRevision, as: ReaderNoteRevision.self), by: \.noteID)
        let markers = Dictionary(grouping: try read(.noteRevisionRetirement, as: ReaderRetiredNoteRevision.self), by: \.noteID)
        var cleared: [String] = []
        for state in retired {
            try Task.checkCancellation()
            guard let revisions = history[state.noteID] else { continue }
            let existing = markers[state.noteID] ?? []
            let known = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            let observed = state.retiredRevisionIDs(history: revisions, markers: existing)
            for revision in revisions {
                try Task.checkCancellation()
                let covered: Bool
                if case .merge = revision.appendHistory, let observed {
                    covered = revision.parents.allSatisfy(observed.contains)
                } else {
                    covered = false
                }
                let marker = ReaderRetiredNoteRevision(revision)
                guard known[revision.id] != nil || observed?.contains(revision.id) == true || covered else { continue }
                let id = revision.id.uuidString
                if let earlier = known[revision.id] {
                    guard earlier == marker else { throw ReaderNoteError.operationConflict(id) }
                } else {
                    try save(marker, kind: .noteRevisionRetirement, id: id)
                }
                try remove(.noteRevision, id: id)
                try clearRetiredBodyFromBase(id)
                cleared.append(id)
            }
        }
        try discardRetiredNoteSearchRows(cleared)
    }

    func migrateRetiredNoteRevisions() throws {
        let key = "reader:note-revision-retirement-v1"
        guard try checkpoint(for: key) == nil else { return }
        try transaction {
            try reconcileRetiredNoteRevisions()
            try writeCheckpoint(account: key, checkpoint: Data([1]))
        }
    }

    func migrateProtectedPDFRecords(isEncrypted: (ReaderBook) -> Bool) throws {
        let key = "reader:protected-pdf-records-v2"
        guard try checkpoint(for: key) == nil else { return }
        try transaction {
            var protected = Set<ReaderBookGeneration>()
            for var book in try read(.book, as: ReaderBook.self) where book.format == .pdf {
                if book.allowsPersistentAIHistory {
                    guard book.pdfEncrypted == nil, isEncrypted(book) else { continue }
                    book.recordPDFEncryption()
                    try save(book, kind: .book, id: book.id)
                } else if book.coverPreview != nil {
                    book.recordPDFEncryption()
                    try save(book, kind: .book, id: book.id)
                }
                protected.insert(book.generation)
            }
            try removeProtectedBookConversations(protected)
            try writeCheckpoint(account: key, checkpoint: Data([1]))
        }
    }

    private func retiredNoteRevision(_ id: String) throws -> ReaderRetiredNoteRevision? {
        guard let marker = try read(.noteRevisionRetirement, id: id, as: ReaderRetiredNoteRevision.self),
              try notePhase(marker.noteID) == .retired else { return nil }
        return marker
    }

    private func verifyRetiredRevision(_ payload: Data, matches marker: ReaderRetiredNoteRevision) throws {
        let revision = try JSONDecoder().decode(ReaderNoteRevision.self, from: payload)
        guard ReaderRetiredNoteRevision(revision) == marker else { throw ReaderNoteError.operationConflict(marker.id.uuidString) }
    }

    private func clearRetiredBodyFromBase(_ id: String) throws {
        try withStatement("UPDATE reader_cloud_values SET payload = NULL WHERE kind = 'noteRevision' AND id = ?1") {
            try bind(id, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    private func readAIRecords<Value: Decodable>(_ kind: ReaderRecordKind, source: ReaderAIConversationSource, as type: Value.Type)
        throws -> [Value] {
        let key = source.storageKey
        return try withStatement("SELECT payload FROM reader_records WHERE kind = ?1 AND id >= ?2 AND id < ?3") {
            statement in
            try bind(kind.rawValue, at: 1, statement)
            try bind(key + ":", at: 2, statement)
            try bind(key + ";", at: 3, statement)
            let decoder = JSONDecoder()
            var values: [Value] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return values
                case SQLITE_ROW:
                    guard let payload = data(statement, 0) else { throw failure }
                    values.append(try decoder.decode(type, from: payload))
                default: throw failure
                }
            }
        }
    }

    func aiConversationGeneration(for source: ReaderAIConversationSource) throws -> Int {
        (try readAIRecords(.aiClosure, source: source, as: ReaderAIConversationClosure.self).map(\.generation).max() ?? -1) + 1
    }

    func aiConversationHistory(for source: ReaderAIConversationSource) throws -> ReaderAIConversationHistory {
        try ReaderAIConversationHistory(generation: aiConversationGeneration(for: source),
                                        records: readAIRecords(.aiTurn, source: source, as: ReaderAIRecordedTurn.self))
    }

    func hasActiveNote(_ id: UUID, publicOnly: Bool = false) throws -> Bool {
        guard try notePhase(id) == .active else { return false }
        return try withStatement("""
            SELECT COUNT(*) FROM reader_records
            WHERE kind = 'noteRevision' AND json_extract(CAST(payload AS TEXT), '$.noteID') = ?1
            HAVING COUNT(*) > 0 AND (?2 = 0 OR MAX(coalesce(json_extract(CAST(payload AS TEXT), '$.privateNote'), 0)) = 0)
            """) { statement in
            try bind(id.uuidString, at: 1, statement)
            guard sqlite3_bind_int(statement, 2, publicOnly ? 1 : 0) == SQLITE_OK else { throw failure }
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func notePhase(_ id: UUID) throws -> ReaderNoteLifecycle.Phase {
        try read(.noteLifecycle, id: id.uuidString, as: ReaderNoteLifecycle.self)?.phase ?? .active
    }

    private func isProtectedAIHistory(_ source: ReaderAIConversationSource?) throws -> Bool {
        guard let scope = source?.bookScope, let book = try read(.book, id: scope.bookID, as: ReaderBook.self),
              book.generation == scope else { return false }
        return !book.allowsPersistentAIHistory
    }

    private func acceptsAIRecord(kind: ReaderRecordKind, id: String, payload: Data) throws -> Bool {
        try ReaderCloudMerge.decode(.init(kind: kind, id: id, version: "record", payload: payload))
        let source = try ReaderPendingChange(kind: kind, id: id, version: "record", payload: payload).aiHistorySource()
        if case .note(let note) = source, try notePhase(note) == .retired { return false }
        if try isProtectedAIHistory(source) { return false }
        let decoder = JSONDecoder()
        let existing = try recordPayload(table: "reader_records", kind: kind, id: id)
        if kind == .aiTurn {
            let turn = try decoder.decode(ReaderAIRecordedTurn.self, from: payload)
            guard try turn.generation >= aiConversationGeneration(for: turn.source) else { return false }
            if let existing, try decoder.decode(ReaderAIRecordedTurn.self, from: existing) != turn {
                throw ReaderFailure.invalidCloudData
            }
        } else if let existing, !ReaderCloudMerge.equivalent(existing, payload) {
            throw ReaderFailure.invalidCloudData
        }
        return true
    }

    private func retireAIConversation(_ closure: ReaderAIConversationClosure) throws {
        let records = try readAIRecords(.aiTurn, source: closure.source, as: ReaderAIRecordedTurn.self)
        for turn in records where turn.generation <= closure.generation {
            try forgetRecord(kind: .aiTurn, id: turn.recordID)
        }
    }

    private func removeRetiredNoteConversations(_ id: UUID) throws {
        let source = ReaderAIConversationSource.note(id)
        for turn in try readAIRecords(.aiTurn, source: source, as: ReaderAIRecordedTurn.self) {
            try forgetRecord(kind: .aiTurn, id: turn.recordID)
        }
        for closure in try readAIRecords(.aiClosure, source: source, as: ReaderAIConversationClosure.self) {
            try forgetRecord(kind: .aiClosure, id: closure.recordID)
        }
    }

    private func removeProtectedBookConversations(_ scopes: Set<ReaderBookGeneration>) throws {
        guard !scopes.isEmpty else { return }
        for turn in try read(.aiTurn, as: ReaderAIRecordedTurn.self) where
            turn.source.bookScope.map(scopes.contains) == true {
            try forgetRecord(kind: .aiTurn, id: turn.recordID)
        }
        for closure in try read(.aiClosure, as: ReaderAIConversationClosure.self) where
            closure.source.bookScope.map(scopes.contains) == true {
            try forgetRecord(kind: .aiClosure, id: closure.recordID)
        }
    }

    func pendingPDFEdits(for bookID: String? = nil) throws -> [ReaderPendingPDFEdit] {
        try withStatement("SELECT payload FROM reader_pending_pdf_edits WHERE ?1 IS NULL OR book_id = ?1 ORDER BY rowid") {
            statement in
            if let bookID { try bind(bookID, at: 1, statement) }
            else if sqlite3_bind_null(statement, 1) != SQLITE_OK { throw failure }
            var edits: [ReaderPendingPDFEdit] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return edits
                case SQLITE_ROW:
                    guard let payload = data(statement, 0) else { throw failure }
                    edits.append(try JSONDecoder().decode(ReaderPendingPDFEdit.self, from: payload))
                default: throw failure
                }
            }
        }
    }

    func queuePDFEdit(_ edit: ReaderPendingPDFEdit) throws {
        try withStatement("INSERT INTO reader_pending_pdf_edits (book_id, payload) VALUES (?1, ?2)") { statement in
            try bind(edit.scope.bookID, at: 1, statement)
            try bind(JSONEncoder().encode(edit), at: 2, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func finishPDFEdit(_ edit: ReaderPendingPDFEdit) throws {
        try queueClosedFile(.init(kind: .pendingPDFEdit, filename: edit.id.uuidString, fingerprint: edit.scope.bookID))
        if let file = edit.prepared?.file {
            try queueClosedFile(.init(kind: .revision, filename: "\(file.fingerprint).pdf", fingerprint: file.fingerprint))
        }
        try withStatement("DELETE FROM reader_pending_pdf_edits WHERE book_id = ?1") { statement in
            try bind(edit.scope.bookID, at: 1, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func updatePDFEdit(_ edit: ReaderPendingPDFEdit) throws {
        try withStatement("UPDATE reader_pending_pdf_edits SET payload = ?2 WHERE book_id = ?1") { statement in
            try bind(edit.scope.bookID, at: 1, statement)
            try bind(JSONEncoder().encode(edit), at: 2, statement)
            guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(connection) == 1 else { throw failure }
        }
    }

    func backupRecords(readingOnly: Bool = false) throws -> [ReaderBackupRecord] {
        let filter = readingOnly ? "entry.kind IN ('book', 'bookmark', 'pdfMark', 'textMark') AND " : ""
        return try withStatement("""
            SELECT entry.kind, entry.id, entry.payload FROM reader_records entry
            WHERE \(filter)entry.kind != 'bookClosure' AND (entry.kind != 'membership' OR EXISTS(
                SELECT 1 FROM reader_records collection WHERE collection.kind = 'collection'
                    AND collection.id = json_extract(CAST(entry.payload AS TEXT), '$.collectionID')
            ))
            ORDER BY entry.kind, entry.id
            """) { statement in
            var records: [ReaderBackupRecord] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return records
                case SQLITE_ROW:
                    guard let name = text(statement, 0), let kind = ReaderRecordKind(rawValue: name),
                          let id = text(statement, 1), let payload = data(statement, 2) else { throw failure }
                    records.append(.init(kind: kind, id: id, payload: payload))
                default: throw failure
                }
            }
        }
    }

    func currentPayload(of record: ReaderBackupRecord) throws -> Data? {
        try recordPayload(table: "reader_records", kind: record.kind, id: record.id)
    }

    private func noteAttachmentReferenceIDs(includingStaged: Bool = false) throws -> Set<UUID> {
        let applied = "SELECT payload FROM reader_records WHERE kind = 'noteRevision'"
        let staged = "SELECT payload FROM reader_cloud_inbox WHERE kind = 'noteRevision' AND payload IS NOT NULL"
        let query = includingStaged ? "\(applied) UNION ALL \(staged)" : applied
        let decoder = JSONDecoder()
        return try withStatement(query) { statement in
            var references = Set<UUID>()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return references
                case SQLITE_ROW:
                    guard let payload = data(statement, 0), !payload.isEmpty else {
                        throw ReaderFailure.storage(String(appLocalized: "A library record is unreadable."))
                    }
                    let revision = try decoder.decode(ReaderNoteRevision.self, from: payload)
                    references.formUnion(ReaderNoteAttachmentReference.read(revision.markdown).map(\.id))
                default: throw failure
                }
            }
        }
    }

    func reclaimableNoteAttachments() throws -> [ReaderNoteAttachment] {
        let retired = try read(.noteLifecycle, as: ReaderNoteLifecycle.self).filter { $0.phase == .retired }
        guard !retired.isEmpty else { return [] }
        let decoder = JSONDecoder()
        let acknowledged = Set(try retired.compactMap { state -> UUID? in
            guard let payload = try recordPayload(table: "reader_cloud_values", kind: .noteLifecycle, id: state.noteID.uuidString),
                  try decoder.decode(ReaderNoteLifecycle.self, from: payload).phase == .retired else { return nil }
            return state.noteID
        })
        guard !acknowledged.isEmpty else { return [] }
        let attachments = try read(.noteAttachment, as: ReaderNoteAttachment.self).filter { acknowledged.contains($0.noteID) }
        guard !attachments.isEmpty else { return [] }
        let referenced = try noteAttachmentReferenceIDs(includingStaged: true)
        return try attachments.filter { attachment in
            guard !referenced.contains(attachment.id),
                  let published = try recordPayload(table: "reader_cloud_values", kind: .noteAttachment, id: attachment.id.uuidString)
            else { return false }
            return try decoder.decode(ReaderNoteAttachment.self, from: published).sameFile(as: attachment)
        }
    }

    func backupCatalogRecords() throws -> [ReaderBackupRecord] {
        let records = try backupRecords()
        let books = Set(try records.filter { $0.kind == .book }.compactMap { record -> ReaderBookGeneration? in
            let book = try JSONDecoder().decode(ReaderBook.self, from: record.payload)
            return book.allowsPersistentAIHistory ? book.generation : nil
        })
        let notes = Set(try records.filter { $0.kind.rawValue == "noteRevision" }
            .map { try JSONDecoder().decode(ReaderAIHistoryNoteID.self, from: $0.payload).noteID })
        let tags = Set(records.filter { $0.kind == .noteTag }.map(\.id))
        let retired = Set(try read(.noteLifecycle, as: ReaderNoteLifecycle.self).filter { $0.phase == .retired }.map(\.noteID))
        let attachmentIDs = retired.isEmpty ? [] : try noteAttachmentReferenceIDs()
        let publishable = try records.filter { record in
            if record.kind == .noteRevisionRetirement {
                return try retired.contains(JSONDecoder().decode(ReaderRetiredNoteRevision.self, from: record.payload).noteID)
            }
            if let owner = try record.noteOrganizationOwner() {
                if record.kind == .noteAttachment, retired.contains(owner.noteID) {
                    return UUID(uuidString: record.id).map(attachmentIDs.contains) ?? false
                }
                return (notes.contains(owner.noteID) || retired.contains(owner.noteID))
                    && (owner.tagID.map { tags.contains($0.uuidString) } ?? true)
            }
            switch try ReaderPendingChange(kind: record.kind, id: record.id, version: "backup", payload: record.payload).aiHistorySource() {
            case .book(let scope, _): return books.contains(scope)
            case .note(let id): return notes.contains(id) && !retired.contains(id)
            case nil: return true
            }
        }
        var rows = try publishable.map { row -> ReaderBackupRecord in
            var record = row
            if record.kind == .pdfMark { record.annotationVersion = try pdfAnnotationVersion(record.id) }
            return record
        }
        var annotationIDs = Set(rows.lazy.filter { $0.kind == .pdfMark }.map(\.id))
        for revision in try read(.pdfRevision, as: ReaderPDFRevision.self) {
            for annotation in revision.embeddedAnnotations ?? [] {
                guard annotationIDs.insert(annotation.id).inserted,
                      let deleted = try pdfAnnotationVersion(annotation.id) else { continue }
                var fields: [String: Any] = ["bookID": revision.bookID]
                fields["libraryGeneration"] = revision.libraryGeneration
                fields["nativeOriginID"] = annotation.nativeOriginID
                rows.append(.init(kind: .pdfMark, id: annotation.id,
                                  payload: try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys),
                                  annotationVersion: deleted, annotationDeleted: true))
            }
        }
        return rows
    }

    func restorePDFAnnotation(_ record: ReaderBackupRecord, current: Data?, replacing: Bool) throws {
        let previous = try pdfAnnotationVersion(record.id)
        let archived = record.annotationVersion
        let deleted = record.annotationDeleted == true
        if !replacing {
            if current != nil || (!deleted && previous != nil) { return }
            if let previous,
               (archived.flatMap(ReaderPDFAnnotationVersion.counter(of:)) ?? 0)
                    <= (ReaderPDFAnnotationVersion.counter(of: previous) ?? 0) { return }
        }
        try writePayload(deleted ? nil : record.payload, kind: .pdfMark, id: record.id)
        if previous == nil, let archived {
            try writePending(.pdfMark, id: record.id, version: archived)
        } else {
            try recordChange(.pdfMark, id: record.id, after: archived)
        }
    }

    func hasRecordHistory(_ kind: ReaderRecordKind, id: String) throws -> Bool {
        try withStatement("""
            SELECT id FROM reader_records WHERE kind = ?1 AND id = ?2
            UNION ALL SELECT id FROM reader_outbox WHERE kind = ?1 AND id = ?2
            UNION ALL SELECT id FROM reader_cloud_base WHERE kind = ?1 AND id = ?2
            LIMIT 1
            """) { statement in
            try bind(kind.rawValue, at: 1, statement)
            try bind(id, at: 2, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func remove(_ kind: ReaderRecordKind, id: String) throws {
        let payload = try recordPayload(table: "reader_records", kind: kind, id: id)
        if let scope = try ReaderPendingChange(kind: kind, id: id, version: "", payload: payload).scope(),
           try isLocalBook(scope.bookID) {
            try writePayload(nil, kind: kind, id: id)
            return
        }
        if kind.tracksCollectionLifecycle {
            try writeCollectionChange(nil, kind: kind, id: id)
            return
        }
        try writePayload(nil, kind: kind, id: id)
        try recordChange(kind, id: id)
    }

    // A receiving device needs the closure and ancestry record before the server can discard the original body.
    private static let readyNoteBodyUpload = """
        (o.kind != 'noteRevision' OR r.payload IS NOT NULL OR EXISTS (
            SELECT 1 FROM reader_records marker
            JOIN reader_cloud_base marker_receipt ON marker_receipt.kind = marker.kind AND marker_receipt.id = marker.id
            JOIN reader_cloud_values closure ON closure.kind = 'noteLifecycle'
                AND closure.id = json_extract(CAST(marker.payload AS TEXT), '$.noteID')
            WHERE marker.kind = 'noteRevisionRetirement' AND marker.id = o.id
                AND json_extract(CAST(closure.payload AS TEXT), '$.phase') = 'retired'
        ))
        """

    func pendingChanges(limit: Int, batch: ReaderCloudChangeBatch = .all) throws -> [ReaderPendingChange] {
        try withStatement("""
            SELECT o.kind, o.id, o.version, r.payload
            FROM reader_outbox o
            LEFT JOIN reader_records r ON o.kind = r.kind AND o.id = r.id
            WHERE (?1 = 0 OR (?1 = 1 AND (o.kind NOT IN ('pdfRevision', 'epubRevision', 'noteAttachment') OR r.payload IS NULL))
                          OR (?1 = 2 AND o.kind IN ('pdfRevision', 'epubRevision', 'noteAttachment') AND r.payload IS NOT NULL))
                AND \(Self.readyNoteBodyUpload)
            ORDER BY CASE o.kind WHEN 'bookClosure' THEN 0 WHEN 'pdfRevision' THEN 1 WHEN 'epubRevision' THEN 1 ELSE 2 END, o.rowid LIMIT ?2
            """) { statement in
            guard limit > 0, sqlite3_bind_int(statement, 1, batch.rawValue) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 2, Int64(limit)) == SQLITE_OK else { return [] }
            var changes: [ReaderPendingChange] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE:
                    return changes
                case SQLITE_ROW:
                    guard let rawKind = text(statement, 0), let kind = ReaderRecordKind(rawValue: rawKind),
                          let id = text(statement, 1), let version = text(statement, 2) else { throw failure }
                    changes.append(ReaderPendingChange(
                        kind: kind, id: id, version: version, payload: data(statement, 3)))
                default:
                    throw failure
                }
            }
        }
    }

    func cloudRecordSummaries(stage: ReaderCloudRecordStage, search: String, offset: Int, limit: Int)
        throws -> [ReaderCloudRecordSummary] {
        let source = switch stage {
        case .upload: """
            SELECT o.kind, o.id, o.version, r.payload, o.rowid AS seq FROM reader_outbox o
            LEFT JOIN reader_records r USING (kind, id)
            """
        case .incoming: """
            SELECT kind, id, version, payload, sequence AS seq FROM reader_cloud_inbox
            """
        case .known: """
            SELECT b.kind, b.id, b.version, v.payload, b.rowid AS seq FROM reader_cloud_base b
            LEFT JOIN reader_cloud_values v USING (kind, id)
            """
        }
        return try withStatement("""
            WITH records AS (
                SELECT s.*, CASE WHEN json_valid(CAST(s.payload AS TEXT)) THEN CAST(s.payload AS TEXT) END AS body
                FROM (\(source)) s
            ), named AS (
                SELECT r.*, prior.version AS cloudVersion,
                       r.kind || '.' || r.id || CASE WHEN r.kind = 'book'
                           AND json_extract(r.body, '$.libraryGeneration') > 0
                           THEN ':' || json_extract(r.body, '$.libraryGeneration') ELSE '' END AS recordName,
                       coalesce(json_extract(CAST(book.payload AS TEXT), '$.title'),
                           CASE WHEN r.kind = 'book' THEN json_extract(r.body, '$.title') END) AS bookTitle,
                       CASE WHEN r.kind IN ('pdfRevision', 'epubRevision')
                           THEN nullif(json_extract(r.body, '$.details.title'), '') END AS revisionTitle
                FROM records r
                LEFT JOIN reader_cloud_base prior USING (kind, id)
                LEFT JOIN reader_records book ON book.kind = 'book' AND book.id =
                    CASE WHEN r.kind = 'book' THEN r.id ELSE json_extract(r.body, '$.bookID') END
                    AND json_valid(CAST(book.payload AS TEXT))
            )
            SELECT kind, id, version, payload, cloudVersion, bookTitle, revisionTitle FROM named
            WHERE ?1 = '' OR instr(lower(recordName), lower(?1)) > 0
                OR instr(lower(version), lower(?1)) > 0 OR instr(lower(bookTitle), lower(?1)) > 0
                OR instr(lower(revisionTitle), lower(?1)) > 0
            ORDER BY seq DESC LIMIT ?2 OFFSET ?3
            """) { statement in
            try bind(search, at: 1, statement)
            guard sqlite3_bind_int64(statement, 2, Int64(limit)) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 3, Int64(offset)) == SQLITE_OK else { throw failure }
            var records: [ReaderCloudRecordSummary] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return records
                case SQLITE_ROW:
                    guard let rawKind = text(statement, 0), let kind = ReaderRecordKind(rawValue: rawKind),
                          let id = text(statement, 1), let version = text(statement, 2) else { throw failure }
                    let payload = data(statement, 3)
                    var issue: String?
                    if stage == .upload {
                        do { try ReaderCloudMerge.decode(.init(kind: kind, id: id, version: version, payload: payload)) }
                        catch { issue = error.localizedDescription }
                    }
                    records.append(.init(id: .init(kind: kind, recordID: id, version: version),
                                         bookTitle: text(statement, 5), revisionTitle: text(statement, 6),
                                         cloudVersion: text(statement, 4), bytes: payload?.count, validationError: issue))
                default: throw failure
                }
            }
        }
    }

    func hasPendingPersonalNoteChanges() throws -> Bool {
        try withStatement("""
            SELECT 1 FROM reader_outbox
            WHERE kind IN ('noteRevision', 'noteAttachment', 'noteLifecycle', 'noteRevisionRetirement', 'notebook', 'notePlacement',
                           'noteTag', 'noteTagLink', 'notePin') LIMIT 1
            """) {
            switch sqlite3_step($0) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func cloudSystemFields(kind: ReaderRecordKind, id: String) throws -> Data? {
        try withStatement("SELECT system_fields FROM reader_cloud_base WHERE kind = ? AND id = ?") { statement in
            try bind(kind.rawValue, at: 1, statement)
            try bind(id, at: 2, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return data(statement, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func cloudUpload(for change: ReaderPendingChange) throws -> ReaderCloudUpload? {
        if let scope = try change.scope() {
            if try isClosed(scope) || isLocalBook(scope.bookID) { return nil }
            if let current = try read(.book, id: scope.bookID, as: ReaderBook.self),
               scope.number != current.generation.number { return nil }
        }
        return try withStatement("""
            SELECT b.system_fields, v.payload FROM reader_outbox o
            LEFT JOIN reader_cloud_base b ON o.kind = b.kind AND o.id = b.id
            LEFT JOIN reader_records r ON o.kind = r.kind AND o.id = r.id
            LEFT JOIN reader_cloud_values v ON o.kind = v.kind AND o.id = v.id
            WHERE o.kind = ? AND o.id = ? AND o.version = ? AND \(Self.readyNoteBodyUpload)
            """) { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bind(change.version, at: 3, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                struct RevisionFile: Decodable {
                    let file: ReaderFileIdentity
                    let folderBacked: Bool?
                }
                let fields = data(statement, 0)
                let publishedFile = if change.kind.isFileRevision, fields?.isEmpty == false, let payload = data(statement, 1) {
                    if let saved = try? JSONDecoder().decode(RevisionFile.self, from: payload), saved.folderBacked != true {
                        saved.file
                    } else { nil as ReaderFileIdentity? }
                } else { nil as ReaderFileIdentity? }
                return ReaderCloudUpload(systemFields: fields, publishedRevisionFile: publishedFile)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func prepareCloudUpload(for change: ReaderPendingChange) throws -> ReaderCloudUpload? {
        try transaction {
            guard let upload = try cloudUpload(for: change) else { return nil }
            let base = try cloudVersion(kind: change.kind, id: change.id) ?? ""
            try withStatement("""
                INSERT INTO reader_cloud_submissions (kind, id, version, base_version)
                VALUES (?1, ?2, ?3, ?4)
                ON CONFLICT (kind, id, version) DO UPDATE SET base_version = excluded.base_version
                """) { statement in
                try bind(change.kind.rawValue, at: 1, statement)
                try bind(change.id, at: 2, statement)
                try bind(change.version, at: 3, statement)
                try bind(base, at: 4, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
            return upload
        }
    }

    func acknowledge(_ change: ReaderPendingChange, systemFields: Data) throws {
        try transaction {
            if let scope = try change.scope(), try isClosed(scope) { return }
            if change.kind == .book, let scope = try change.scope(),
               let current = try read(.book, id: scope.bookID, as: ReaderBook.self),
               current.generation != scope { return }
            guard try settleSubmittedChange(change, systemFields: systemFields) == true else { return }
            if change.kind == .bookClosure, let payload = change.payload {
                let closed = try JSONDecoder().decode(ReaderBookClosure.self, from: payload)
                try queueCloudAssetCleanup(closed.scope)
            }
        }
    }

    /// Returns nil for a change that did not originate from an outstanding local upload.
    private func settleSubmittedChange(_ change: ReaderPendingChange, systemFields: Data) throws -> Bool? {
        let base = try withStatement("""
            SELECT base_version FROM reader_cloud_submissions WHERE kind = ?1 AND id = ?2 AND version = ?3
            """) { statement -> String? in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bind(change.version, at: 3, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return text(statement, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
        guard let base else { return nil }
        let current = try cloudVersion(kind: change.kind, id: change.id) ?? ""
        let accepted = current == base || current == change.version
        try withStatement("""
            DELETE FROM reader_cloud_submissions WHERE kind = ?1 AND id = ?2
            AND (version = ?3 OR base_version = ?4)
            """) { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bind(change.version, at: 3, statement)
            try bind(base, at: 4, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        guard accepted else { return false }
        if current != change.version { try writeCloudBase(change, systemFields: systemFields) }
        try clearPending(change)
        return true
    }

    func stageRemote(_ changes: [ReaderRemoteRecord]) throws {
        try transaction {
            var notePayloads: [String: Data] = [:]
            for remote in changes {
                let change = remote.change
                try ReaderCloudMerge.decode(change)
                if change.kind.isAIHistory, try isProtectedAIHistory(change.aiHistorySource()) { continue }
                if change.kind == .noteRevision, let payload = change.payload {
                    if let prior = notePayloads[change.id] {
                        guard let combined = try ReaderCloudMerge.coalescingNoteRevisions(prior, payload)
                        else { throw ReaderNoteError.operationConflict(change.id) }
                        notePayloads[change.id] = combined
                    } else {
                        notePayloads[change.id] = payload
                    }
                }
                try withStatement("""
                    INSERT OR IGNORE INTO reader_cloud_inbox (kind, id, version, payload, system_fields)
                    VALUES (?, ?, ?, ?, ?)
                    """) { statement in
                    try bind(change.kind.rawValue, at: 1, statement)
                    try bind(change.id, at: 2, statement)
                    try bind(change.version, at: 3, statement)
                    try bindOptional(change.payload, at: 4, statement)
                    try bind(remote.systemFields, at: 5, statement)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
                }
            }
        }
    }

    func advanceCloudCheckpoint(account: String, checkpoint: Data) throws -> Bool {
        do {
            return try transaction {
                try applyStagedCatalogPageInTransaction(account: account, checkpoint: checkpoint)
            }
        } catch ReaderNoteError.operationConflict(let id) {
            // The cursor did not advance. Allow the next fetch to replace this payload.
            try withStatement("DELETE FROM reader_cloud_inbox WHERE kind = 'noteRevision' AND id = ?1") { statement in
                try bind(id, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
            throw ReaderNoteError.operationConflict(id)
        }
    }

    func applyStagedCatalogPageInTransaction(account: String, checkpoint: Data) throws -> Bool {
        precondition(sqlite3_get_autocommit(connection) == 0)
        let remote = try stagedRemote()
        for item in remote where item.change.kind == .bookClosure { try applyRemote(item) }
        for item in remote where item.change.kind == .aiClosure { try applyRemote(item) }
        for item in remote where item.change.kind != .bookClosure && item.change.kind != .aiClosure { try applyRemote(item) }
        if remote.contains(where: { $0.change.kind == .noteRevision }) { try reconcileNoteAppends() }
        if remote.contains(where: { [.noteLifecycle, .noteRevisionRetirement, .noteRevision].contains($0.change.kind) }) {
            try reconcileRetiredNoteRevisions()
        }
        try execute("DELETE FROM reader_cloud_inbox")
        try writeCheckpoint(account: account, checkpoint: checkpoint)
        return !remote.isEmpty
    }

    func resolveServerConflict(_ remote: ReaderRemoteRecord) throws {
        try ReaderCloudMerge.decode(remote.change)
        try transaction {
            try applyRemote(remote, resolvingConflict: true)
            if remote.change.kind == .noteRevision { try reconcileNoteAppends() }
            if [.noteLifecycle, .noteRevisionRetirement, .noteRevision].contains(remote.change.kind) {
                try reconcileRetiredNoteRevisions()
            }
        }
    }

    func resetCloudCheckpoint(account: String, discardInbox: Bool = true) throws {
        try transaction {
            try withStatement("DELETE FROM reader_cloud_state WHERE account = ?") { statement in
                try bind(account, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
            if discardInbox { try execute("DELETE FROM reader_cloud_inbox") }
        }
    }

    func checkpoint(for account: String) throws -> Data? {
        try withStatement("SELECT checkpoint FROM reader_cloud_state WHERE account = ?") { statement in
            try bind(account, at: 1, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return data(statement, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func applyRemoteBatch(account: String, checkpoint: Data, apply: () throws -> Void) throws {
        try transaction {
            try apply()
            try writeCheckpoint(account: account, checkpoint: checkpoint)
        }
    }

    // A library database belongs to one account partition. Keep this independent of its resettable sync cursors.
    private static let lastSuccessfulSyncKey = "reader:lastSuccessfulSync"

    func lastSuccessfulCloudSync() throws -> Date? {
        try checkpoint(for: Self.lastSuccessfulSyncKey).map { try JSONDecoder().decode(Date.self, from: $0) }
    }

    func saveSuccessfulCloudSync(at date: Date) throws {
        try writeCheckpoint(account: Self.lastSuccessfulSyncKey, checkpoint: JSONEncoder().encode(date))
    }

    private func writeCheckpoint(account: String, checkpoint: Data) throws {
        try withStatement("""
            INSERT INTO reader_cloud_state (account, checkpoint) VALUES (?, ?)
            ON CONFLICT (account) DO UPDATE SET checkpoint = excluded.checkpoint
            """) { statement in
            try bind(account, at: 1, statement)
            try bind(checkpoint, at: 2, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func writeCloudBase(_ change: ReaderPendingChange, systemFields: Data) throws {
        try withStatement("""
            INSERT INTO reader_cloud_base (kind, id, version, system_fields) VALUES (?, ?, ?, ?)
            ON CONFLICT (kind, id) DO UPDATE SET
                version = excluded.version,
                system_fields = excluded.system_fields
            """) { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bind(change.version, at: 3, statement)
            try bind(systemFields, at: 4, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        let retainedPayload = if change.kind == .noteRevision, try retiredNoteRevision(change.id) != nil {
            nil as Data?
        } else {
            change.payload
        }
        try withStatement("""
            INSERT INTO reader_cloud_values (kind, id, payload) VALUES (?, ?, ?)
            ON CONFLICT (kind, id) DO UPDATE SET payload = excluded.payload
            """) { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bindOptional(retainedPayload, at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func applyRemote(_ remote: ReaderRemoteRecord, resolvingConflict: Bool = false) throws {
        let change = remote.change
        let kind = change.kind
        let id = change.id
        if let scope = try change.scope(), try isLocalBook(scope.bookID) { return }
        if change.payload == nil, let payload = try recordPayload(table: "reader_records", kind: kind, id: id),
           let scope = try ReaderPendingChange(kind: kind, id: id, version: change.version, payload: payload).scope(),
           try isLocalBook(scope.bookID) { return }
        if kind.isAIHistory {
            guard let payload = change.payload, try acceptsAIRecord(kind: kind, id: id, payload: payload) else { return }
        }
        if kind == .noteRevision || kind == .noteGitCommit {
            if kind == .noteRevision, let marker = try read(.noteRevisionRetirement, id: id, as: ReaderRetiredNoteRevision.self) {
                if let payload = change.payload { try verifyRetiredRevision(payload, matches: marker) }
                if try notePhase(marker.noteID) == .retired {
                    try applyRetiredNoteRevision(remote)
                    return
                }
            }
            guard let incoming = change.payload else { return }
            if let existing = try recordPayload(table: "reader_records", kind: kind, id: id),
               !ReaderCloudMerge.equivalent(existing, incoming) {
                guard kind == .noteRevision else { throw ReaderFailure.invalidCloudData }
                guard let combined = try ReaderCloudMerge.coalescingNoteRevisions(existing, incoming)
                else { throw ReaderNoteError.operationConflict(id) }
                try writePayload(combined, kind: kind, id: id)
                // Remember the server receipt without republishing a payload older devices cannot retain.
                if try settleSubmittedChange(change, systemFields: remote.systemFields) == nil {
                    if try cloudVersion(kind: kind, id: id) != change.version {
                        try writeCloudBase(change, systemFields: remote.systemFields)
                    }
                    if let pending = try pendingVersion(kind: kind, id: id) {
                        try clearPending(.init(kind: kind, id: id, version: pending, payload: nil))
                    }
                }
                return
            }
        }
        if kind == .noteRevisionRetirement, let payload = change.payload,
           let existing = try read(.noteRevision, id: id, as: ReaderNoteRevision.self) {
            guard try JSONDecoder().decode(ReaderRetiredNoteRevision.self, from: payload) == ReaderRetiredNoteRevision(existing)
            else { throw ReaderFailure.invalidCloudData }
        }
        if kind == .bookClosure {
            guard let payload = change.payload else { return }
            let closure = try JSONDecoder().decode(ReaderBookClosure.self, from: payload)
            if try isLocalBook(closure.scope.bookID) {
                try writeCloudBase(change, systemFields: remote.systemFields)
                return
            }
            if try settleSubmittedChange(change, systemFields: remote.systemFields) == true {
                try queueCloudAssetCleanup(closure.scope)
                return
            }
            if let base = try recordPayload(table: "reader_cloud_values", kind: kind, id: id),
               ReaderCloudMerge.equivalent(base, payload) { return }
            try applyBookClosure(closure)
            try queueCloudAssetCleanup(closure.scope)
            try writePayload(payload, kind: kind, id: id)
            try writeCloudBase(change, systemFields: remote.systemFields)
            if let pending = try pendingVersion(kind: kind, id: id) {
                try clearPending(.init(kind: kind, id: id, version: pending, payload: nil))
            }
            return
        }
        if let scope = try change.scope() {
            if try isClosed(scope) { return }
            if kind == .book, let current = try read(.book, id: id, as: ReaderBook.self) {
                if scope.number < current.generation.number { return }
                if scope.number > current.generation.number {
                    try forgetRecord(kind: kind, id: id)
                }
            }
        }
        // A catalog replay of our own send acknowledges its version without merging away a later local edit.
        if let accepted = try settleSubmittedChange(change, systemFields: remote.systemFields),
           accepted || !resolvingConflict || !kind.tracksCollectionLifecycle { return }
        let versionSeen = try cloudVersion(kind: kind, id: id)
        guard versionSeen != change.version else { return }
        if try stalePDFAnnotation(change, comparedTo: versionSeen) || staleCollectionChange(change, comparedTo: versionSeen) {
            if resolvingConflict {
                // Refresh the server write token without replacing the newer authoritative version.
                try withStatement("UPDATE reader_cloud_base SET system_fields = ?3 WHERE kind = ?1 AND id = ?2") {
                    try bind(kind.rawValue, at: 1, $0)
                    try bind(id, at: 2, $0)
                    try bind(remote.systemFields, at: 3, $0)
                    guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                }
                try recordChange(kind, id: id)
            }
            return
        }
        if let version = try pendingVersion(kind: kind, id: id) {
            let local = ReaderPendingChange(kind: kind, id: id, version: version,
                                            payload: try recordPayload(table: "reader_records", kind: kind, id: id))
            if local.version == change.version {
                try clearPending(local)
            } else {
                let base = try recordPayload(table: "reader_cloud_values", kind: kind, id: id)
                let merged = try ReaderCloudMerge.merge(local: local, remote: change, base: base)
                var payload = merged.payload
                if kind == .book {
                    payload = try ReaderCloudMerge.keepingBookDetails(in: payload, from: local.payload)
                    payload = try ReaderCloudMerge.keepingBookDetails(in: payload, from: change.payload)
                } else if kind.isFileRevision {
                    payload = try ReaderCloudMerge.keepingRevisionDetails(in: payload, from: local.payload, kind: kind)
                    payload = try ReaderCloudMerge.keepingRevisionDetails(in: payload, from: change.payload, kind: kind)
                }
                if kind.tracksCollectionLifecycle {
                    let newerLifecycle = ReaderCollectionVersion.epoch(of: local) > ReaderCollectionVersion.epoch(of: change)
                    let versionedLocal = ReaderCollectionVersion.decode(local.version)
                    let versionedRemote = ReaderCollectionVersion.decode(change.version)
                    let stampLegacy = !newerLifecycle && versionedRemote == nil && (versionedLocal != nil
                        || versionSeen.flatMap(ReaderCollectionVersion.decode) != nil)
                    let needsNewSequence = !newerLifecycle && versionedRemote != nil
                        && ((versionedRemote?.sequence ?? 0), change.version) > ((versionedLocal?.sequence ?? 0), local.version)
                    if !newerLifecycle, ReaderCloudMerge.equivalent(payload, change.payload), !stampLegacy {
                        try writePayload(payload, kind: kind, id: id)
                        try clearPending(local)
                    } else if !ReaderCloudMerge.equivalent(payload, local.payload) || stampLegacy || needsNewSequence {
                        try writeCollectionChange(payload, kind: kind, id: id, after: change.version)
                    }
                } else {
                    try writePayload(payload, kind: kind, id: id)
                    if ReaderCloudMerge.equivalent(payload, change.payload) {
                        try clearPending(local)
                    } else if !ReaderCloudMerge.equivalent(payload, local.payload) || kind.isNoteOrganization
                        || (kind == .pdfMark && supersedesPDFAnnotationVersion(change.version, local.version)) {
                        try recordChange(kind, id: id, after: change.version)
                    }
                }
                // A replay can produce the same copy ID after a user has removed that copy.
                if let conflict = merged.conflict,
                   try recordPayload(table: "reader_records", kind: conflict.kind, id: conflict.id) == nil,
                   try pendingVersion(kind: conflict.kind, id: conflict.id) == nil,
                   try cloudVersion(kind: conflict.kind, id: conflict.id) == nil {
                    try writePayload(conflict.payload, kind: conflict.kind, id: conflict.id)
                    try recordChange(conflict.kind, id: conflict.id)
                }
            }
        } else {
            var payload = change.payload
            if kind == .book {
                let previous = try recordPayload(table: "reader_records", kind: kind, id: id)
                payload = try ReaderCloudMerge.keepingBookDetails(in: payload, from: previous)
                payload = try ReaderCloudMerge.reconcilingReadingState(in: payload, with: previous)
            } else if kind.isFileRevision {
                let previous = try recordPayload(table: "reader_records", kind: kind, id: id)
                payload = try ReaderCloudMerge.keepingRevisionDetails(in: payload, from: previous, kind: kind)
            } else if kind == .membership {
                let previous = try recordPayload(table: "reader_records", kind: kind, id: id)
                payload = try ReaderCloudMerge.keepingCollectionOrderKey(in: payload, from: previous)
            } else if kind.isNoteOrganization {
                let previous = try recordPayload(table: "reader_records", kind: kind, id: id)
                payload = try ReaderCloudMerge.noteOrganizationPayload(kind, local: previous, remote: payload)
            }
            let changedPayload = !ReaderCloudMerge.equivalent(payload, change.payload)
            let stampLegacyCollection = kind.tracksCollectionLifecycle && ReaderCollectionVersion.decode(change.version) == nil
                && versionSeen.flatMap(ReaderCollectionVersion.decode) != nil
            if kind.tracksCollectionLifecycle && (changedPayload || stampLegacyCollection) {
                try writeCollectionChange(payload, kind: kind, id: id, after: change.version)
            } else {
                try writePayload(payload, kind: kind, id: id)
                if changedPayload { try recordChange(kind, id: id) }
            }
        }
        try writeCloudBase(change, systemFields: remote.systemFields)
        if kind == .aiClosure, let payload = change.payload {
            try retireAIConversation(try JSONDecoder().decode(ReaderAIConversationClosure.self, from: payload))
        }
    }

    private func applyRetiredNoteRevision(_ remote: ReaderRemoteRecord) throws {
        let change = remote.change
        let id = change.id
        let previouslySeen = try cloudVersion(kind: .noteRevision, id: id)
        _ = try settleSubmittedChange(change, systemFields: remote.systemFields)
        try writeCloudBase(change, systemFields: remote.systemFields)
        try writePayload(nil, kind: .noteRevision, id: id)
        try discardRetiredNoteSearchRows([id])
        let pending = try pendingVersion(kind: .noteRevision, id: id)
        if change.payload == nil {
            if let pending { try clearPending(.init(kind: .noteRevision, id: id, version: pending, payload: nil)) }
        } else if previouslySeen != change.version || pending == nil {
            try recordChange(.noteRevision, id: id, after: change.version)
        }
    }

    private func stagedRemote() throws -> [ReaderRemoteRecord] {
        try withStatement("""
            SELECT kind, id, version, payload, system_fields FROM reader_cloud_inbox ORDER BY sequence
            """) { statement in
            var items: [ReaderRemoteRecord] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return items
                case SQLITE_ROW:
                    guard let key = text(statement, 0), let kind = ReaderRecordKind(rawValue: key),
                          let id = text(statement, 1), let version = text(statement, 2),
                          let fields = data(statement, 4) else { throw ReaderFailure.invalidCloudData }
                    items.append(ReaderRemoteRecord(change: ReaderPendingChange(
                        kind: kind, id: id, version: version, payload: data(statement, 3)), systemFields: fields))
                default: throw failure
                }
            }
        }
    }

    private func pendingVersion(kind: ReaderRecordKind, id: String) throws -> String? {
        try withStatement("SELECT version FROM reader_outbox WHERE kind = ? AND id = ?") {
            try bind(kind.rawValue, at: 1, $0)
            try bind(id, at: 2, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return text($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    private func clearPending(_ change: ReaderPendingChange) throws {
        try withStatement("DELETE FROM reader_outbox WHERE kind = ? AND id = ? AND version = ?") { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bind(change.version, at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func recordPayload(table: String, kind: ReaderRecordKind, id: String) throws -> Data? {
        try withStatement("SELECT payload FROM \(table) WHERE kind = ? AND id = ?") {
            try bind(kind.rawValue, at: 1, $0)
            try bind(id, at: 2, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return data($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    private func writePayload(_ payload: Data?, kind: ReaderRecordKind, id: String) throws {
        if let payload {
            if kind == .book {
                let book = try JSONDecoder().decode(ReaderBook.self, from: payload)
                if !book.allowsPersistentAIHistory {
                    let previous = try read(.book, id: id, as: ReaderBook.self)
                    if previous?.generation != book.generation || previous?.allowsPersistentAIHistory != false {
                        try removeProtectedBookConversations([book.generation])
                    }
                }
            }
            try withStatement("""
                INSERT INTO reader_records (kind, id, payload)
                SELECT ?1, ?2, ?3 WHERE NOT EXISTS (
                    SELECT 1 FROM reader_book_trash_claims
                    WHERE fingerprint = CASE ?1 WHEN 'book' THEN ?2
                       WHEN 'pdfRevision' THEN json_extract(CAST(?3 AS TEXT), '$.file.fingerprint')
                       WHEN 'epubRevision' THEN json_extract(CAST(?3 AS TEXT), '$.file.fingerprint') END
                )
                ON CONFLICT (kind, id) DO UPDATE SET payload = excluded.payload
                """) { statement in
                try bind(kind.rawValue, at: 1, statement)
                try bind(id, at: 2, statement)
                try bind(payload, at: 3, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
                guard sqlite3_changes(connection) == 1 else { throw ReaderBookFolder.Failure.fileUnavailable }
            }
            if kind == .noteLifecycle {
                let state = try JSONDecoder().decode(ReaderNoteLifecycle.self, from: payload)
                if state.phase == .retired { try removeRetiredNoteConversations(state.noteID) }
            }
        } else {
            try withStatement("DELETE FROM reader_records WHERE kind = ? AND id = ?") { statement in
                try bind(kind.rawValue, at: 1, statement)
                try bind(id, at: 2, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
    }

    func pdfAnnotationVersion(_ id: String) throws -> String? {
        try pendingVersion(kind: .pdfMark, id: id) ?? cloudVersion(kind: .pdfMark, id: id)
    }

    func versionPDFAnnotation(_ id: String) throws -> String {
        if let version = try pdfAnnotationVersion(id), ReaderPDFAnnotationVersion.counter(of: version) != nil {
            return version
        }
        return try recordChange(.pdfMark, id: id)
    }

    private func cloudVersion(kind: ReaderRecordKind, id: String) throws -> String? {
        try withStatement("SELECT version FROM reader_cloud_base WHERE kind = ? AND id = ?") {
            try bind(kind.rawValue, at: 1, $0)
            try bind(id, at: 2, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return text($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    private func stalePDFAnnotation(_ change: ReaderPendingChange, comparedTo current: String?) throws -> Bool {
        guard change.kind == .pdfMark, let current,
              let counter = ReaderPDFAnnotationVersion.counter(of: current) else { return false }
        let incoming = ReaderPDFAnnotationVersion.counter(of: change.version)
        if let incoming, incoming < counter { return true }
        if change.payload != nil, (incoming ?? 0) <= counter {
            return try recordPayload(table: "reader_cloud_values", kind: .pdfMark, id: change.id) == nil
        }
        return false
    }

    private func supersedesPDFAnnotationVersion(_ incoming: String, _ pending: String) -> Bool {
        guard let counter = ReaderPDFAnnotationVersion.counter(of: incoming) else { return false }
        return counter >= (ReaderPDFAnnotationVersion.counter(of: pending) ?? 0)
    }

    private func staleCollectionChange(_ change: ReaderPendingChange, comparedTo current: String?) throws -> Bool {
        guard change.kind.tracksCollectionLifecycle, let current else { return false }
        let base = try recordPayload(table: "reader_cloud_values", kind: change.kind, id: change.id)
        let confirmed = ReaderPendingChange(kind: change.kind, id: change.id, version: current, payload: base)
        let currentEpoch = ReaderCollectionVersion.epoch(of: confirmed)
        let incomingEpoch = ReaderCollectionVersion.epoch(of: change)
        if incomingEpoch != currentEpoch { return incomingEpoch < currentEpoch }
        guard let previous = ReaderCollectionVersion.decode(current), let incoming = ReaderCollectionVersion.decode(change.version)
        else { return false }
        return (incoming.sequence, change.version) < (previous.sequence, current)
    }

    private func nextCollectionVersion(_ kind: ReaderRecordKind, id: String, present: Bool, after serverVersion: String?) throws -> String {
        let known = try [(pendingVersion(kind: kind, id: id), "reader_records"),
                         (cloudVersion(kind: kind, id: id), "reader_cloud_values")].compactMap { version, table in
            guard let version else { return nil as ReaderPendingChange? }
            return ReaderPendingChange(kind: kind, id: id, version: version,
                                       payload: try recordPayload(table: table, kind: kind, id: id))
        }
        return try ReaderCollectionVersion.next(present: present, after: known, serverVersion: serverVersion)
    }

    private func writeCollectionChange(_ payload: Data?, kind: ReaderRecordKind, id: String, after serverVersion: String? = nil) throws {
        let version = try nextCollectionVersion(kind, id: id, present: payload != nil, after: serverVersion)
        try writePayload(payload, kind: kind, id: id)
        try writePending(kind, id: id, version: version)
    }

    @discardableResult
    private func recordChange(_ kind: ReaderRecordKind, id: String, after extraVersion: String? = nil) throws -> String {
        let version: String
        if kind == .pdfMark {
            let known = try [pendingVersion(kind: kind, id: id), cloudVersion(kind: kind, id: id), extraVersion]
            version = try ReaderPDFAnnotationVersion.next(after: known.compactMap { $0 })
        } else if kind.tracksCollectionLifecycle {
            let present = try recordPayload(table: "reader_records", kind: kind, id: id) != nil
            version = try nextCollectionVersion(kind, id: id, present: present, after: extraVersion)
        } else {
            version = UUID().uuidString
        }
        try writePending(kind, id: id, version: version)
        return version
    }

    private func writePending(_ kind: ReaderRecordKind, id: String, version: String) throws {
        let payload = try recordPayload(table: "reader_records", kind: kind, id: id)
        if let scope = try ReaderPendingChange(kind: kind, id: id, version: version, payload: payload).scope(),
           try isLocalBook(scope.bookID) { return }
        try withStatement("""
            INSERT INTO reader_outbox (kind, id, version) VALUES (?, ?, ?)
            ON CONFLICT (kind, id) DO UPDATE SET version = excluded.version
            """) { statement in
            try bind(kind.rawValue, at: 1, statement)
            try bind(id, at: 2, statement)
            try bind(version, at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private var failure: ReaderFailure {
        if sqlite3_errcode(connection) == SQLITE_FULL { return .insufficientStorage }
        return .storage(String(cString: sqlite3_errmsg(connection)))
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private func enableWAL() throws {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Self.busyTimeoutMilliseconds))
        // Promoting a lock during a journal mode change can bypass SQLite's busy handler.
        // Use a single deadline for this retry before installing the normal statement timeout.
        while true {
            try Task.checkCancellation()
            let result = sqlite3_exec(connection, "PRAGMA journal_mode = WAL", nil, nil, nil)
            if result == SQLITE_OK { return }
            guard result == SQLITE_BUSY, ContinuousClock.now < deadline else { throw failure }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    private func withStatement<Value>(_ sql: String, _ body: (OpaquePointer) throws -> Value) throws -> Value {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw failure
        }
        defer { sqlite3_finalize(statement) }
        return try body(statement)
    }

    private func bind(_ value: String, at index: Int32, _ statement: OpaquePointer) throws {
        guard sqlite3_bind_text(statement, index, value, -1, transient) == SQLITE_OK else { throw failure }
    }

    private func bind(_ value: Data, at index: Int32, _ statement: OpaquePointer) throws {
        let result = if value.isEmpty {
            sqlite3_bind_zeroblob(statement, index, 0)
        } else {
            value.withUnsafeBytes {
                sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient)
            }
        }
        guard result == SQLITE_OK else { throw failure }
    }

    private func bindOptional(_ value: Data?, at index: Int32, _ statement: OpaquePointer) throws {
        if let value {
            try bind(value, at: index, statement)
        } else if sqlite3_bind_null(statement, index) != SQLITE_OK {
            throw failure
        }
    }

    private func text(_ statement: OpaquePointer, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    private func data(_ statement: OpaquePointer, _ index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        let length = Int(sqlite3_column_bytes(statement, index))
        if length == 0 { return Data() }
        return sqlite3_column_blob(statement, index).map { Data(bytes: $0, count: length) }
    }
}

extension ReaderDatabase {

    func isLocalBook(_ id: String) throws -> Bool {
        try withStatement("SELECT 1 FROM reader_local_books WHERE book_id = ?") {
            try bind(id, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func hasSharedBook(format: ReaderFormat, bytes: Int64) throws -> Bool {
        try withStatement("""
            SELECT 1 FROM reader_records AS book
            WHERE book.kind = 'book' AND json_extract(CAST(book.payload AS TEXT), '$.format') = ?1
                AND json_extract(CAST(book.payload AS TEXT), '$.bytes') = ?2
                AND json_extract(CAST(book.payload AS TEXT), '$.removedAt') IS NULL
                AND NOT EXISTS (SELECT 1 FROM reader_local_books WHERE book_id = book.id)
            LIMIT 1
            """) {
            try bind(format.rawValue, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, bytes) == SQLITE_OK else { throw failure }
            switch sqlite3_step($0) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    func keepBookLocal(_ id: String) throws {
        try withStatement("INSERT OR IGNORE INTO reader_local_books VALUES (?)") {
            try bind(id, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func beginSyncingLocalBook(_ scope: ReaderBookGeneration) throws {
        try withStatement("""
            SELECT 1 FROM reader_cloud_values WHERE kind = 'bookClosure' AND id LIKE ?
              AND json_extract(CAST(payload AS TEXT), '$.scope.number') >= ? LIMIT 1
            """) {
            try bind(scope.bookID + ":%", at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK else { throw failure }
            switch sqlite3_step($0) {
            case SQLITE_DONE: break
            case SQLITE_ROW: throw ReaderFailure.cloudBookGenerationClosed
            default: throw failure
            }
        }
        try withStatement("DELETE FROM reader_local_books WHERE book_id = ?") {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
        for record in try backupRecords() where try record.annotationDeleted != true && record.scope() == scope {
            try recordChange(record.kind, id: record.id)
        }
    }

    func latestClosedGeneration(for bookID: String) throws -> Int? {
        try withStatement("SELECT MAX(generation) FROM reader_book_closures WHERE book_id = ?1") { statement in
            try bind(bookID, at: 1, statement)
            guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
            return sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 0))
        }
    }

    func isClosed(_ scope: ReaderBookGeneration) throws -> Bool {
        try latestClosedGeneration(for: scope.bookID).map { scope.number <= $0 } ?? false
    }

    func closeDeletedBooks(_ generations: Set<ReaderBookGeneration>,
                           trashFiles: (ReaderBook) throws -> [ReaderBookTrashFile]) throws {
        try transaction {
            let date = Date()
            for generation in generations.sorted(by: { $0.key < $1.key }) {
                guard let book = try read(.book, id: generation.bookID, as: ReaderBook.self),
                      book.generation == generation, book.removedAt != nil else { throw ReaderFailure.missingBook }
                for file in try trashFiles(book) {
                    try withStatement("INSERT INTO reader_book_trash_files (payload) VALUES (?)") {
                        try bind(JSONEncoder().encode(file), at: 1, $0)
                        guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
                    }
                }
                let closure = ReaderBookClosure(scope: generation, format: book.format, closedAt: date)
                try applyBookClosure(closure)
                if try !isLocalBook(book.id) { try save(closure, kind: .bookClosure, id: closure.id) }
            }
        }
    }

    func cloudQueueCounts() throws -> (records: Int, files: Int, cleanup: Bool) {
        try withStatement("""
            SELECT (SELECT COUNT(*) FROM reader_outbox),
                   (SELECT COUNT(*) FROM reader_outbox o
                    JOIN reader_records r ON o.kind = r.kind AND o.id = r.id WHERE o.kind IN ('pdfRevision', 'epubRevision')
                      AND COALESCE(json_extract(CAST(r.payload AS TEXT), '$.folderBacked'), 0) = 0)
                       + (SELECT COUNT(*) FROM reader_legacy_cloud_assets),
                   EXISTS(SELECT 1 FROM reader_outbox WHERE kind = 'bookClosure')
                       OR EXISTS(SELECT 1 FROM reader_cloud_asset_cleanup)
            """) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
            return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)),
                    sqlite3_column_int(statement, 2) != 0)
        }
    }

    func pendingCloudAssetCleanup(limit: Int) throws -> [ReaderBookGeneration] {
        try withStatement("SELECT book_id, generation FROM reader_cloud_asset_cleanup ORDER BY rowid LIMIT ?1") {
            statement in
            guard sqlite3_bind_int64(statement, 1, Int64(limit)) == SQLITE_OK else { throw failure }
            var pending: [ReaderBookGeneration] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return pending
                case SQLITE_ROW:
                    guard let id = text(statement, 0) else { throw failure }
                    let scope = ReaderBookGeneration(bookID: id, number: Int(sqlite3_column_int64(statement, 1)))
                    guard scope.isValid else { throw failure }
                    pending.append(scope)
                default: throw failure
                }
            }
        }
    }

    func finishCloudAssetCleanup(_ scope: ReaderBookGeneration) throws {
        try withStatement("DELETE FROM reader_cloud_asset_cleanup WHERE book_id = ?1 AND generation = ?2") {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE
            else { throw failure }
        }
    }

    private func queueCloudAssetCleanup(_ scope: ReaderBookGeneration) throws {
        try withStatement("INSERT OR IGNORE INTO reader_cloud_asset_cleanup (book_id, generation) VALUES (?1, ?2)") {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE
            else { throw failure }
        }
    }

    func queueLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset) throws -> Bool {
        guard try canMigrateLegacyCloudAsset(asset) else { return false }
        try withStatement("""
            INSERT OR IGNORE INTO reader_legacy_cloud_assets(book_id, fingerprint, length) VALUES(?1, ?2, ?3)
            """) { statement in
            try bind(asset.bookID, at: 1, statement)
            try bind(asset.file.fingerprint, at: 2, statement)
            guard sqlite3_bind_int64(statement, 3, asset.file.bytes) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        return true
    }

    func canMigrateLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset) throws -> Bool {
        guard asset.scope.isValid, asset.file.isValid else { throw ReaderFailure.invalidCloudData }
        guard try !isClosed(asset.scope) else { return false }
        return try read(.book, id: asset.bookID, as: ReaderBook.self)?.generation == asset.scope
    }

    func pendingLegacyCloudAssets(limit: Int, now: Date = Date()) throws -> [ReaderLegacyCloudAsset] {
        try withStatement("""
            SELECT book_id, fingerprint, length FROM reader_legacy_cloud_assets
            WHERE retry_after <= ?1 ORDER BY rowid LIMIT ?2
            """) { statement in
            guard limit > 0, sqlite3_bind_double(statement, 1, now.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 2, Int64(limit)) == SQLITE_OK else { throw failure }
            var pending: [ReaderLegacyCloudAsset] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return pending
                case SQLITE_ROW:
                    guard let bookID = text(statement, 0), let fingerprint = text(statement, 1) else { throw failure }
                    let file = ReaderFileIdentity(fingerprint: fingerprint, bytes: sqlite3_column_int64(statement, 2))
                    let asset = ReaderLegacyCloudAsset(bookID: bookID, file: file)
                    guard asset.scope.isValid, file.isValid else { throw ReaderFailure.invalidCloudData }
                    pending.append(asset)
                default: throw failure
                }
            }
        }
    }

    func finishLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset) throws {
        try withStatement("DELETE FROM reader_legacy_cloud_assets WHERE book_id = ?1 AND fingerprint = ?2") { statement in
            try bind(asset.bookID, at: 1, statement)
            try bind(asset.file.fingerprint, at: 2, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func nextLegacyCloudAssetAttempt() throws -> Date? {
        try withStatement("SELECT MIN(retry_after) FROM reader_legacy_cloud_assets") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
            guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
            return Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
        }
    }

    func deferLegacyCloudAsset(_ asset: ReaderLegacyCloudAsset, until date: Date) throws {
        try withStatement("""
            UPDATE reader_legacy_cloud_assets SET retry_after = ?3 WHERE book_id = ?1 AND fingerprint = ?2
            """) { statement in
            try bind(asset.bookID, at: 1, statement)
            try bind(asset.file.fingerprint, at: 2, statement)
            guard sqlite3_bind_double(statement, 3, date.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func recoveredMarks() throws -> [ReaderRecoveredMark] {
        try withStatement("""
            SELECT mark.book_id, mark.generation, mark.kind, mark.id, mark.payload, book.title
            FROM reader_recovered_marks mark LEFT JOIN reader_recovered_book_titles book
              ON mark.book_id = book.book_id AND mark.generation = book.generation
            ORDER BY book.title, mark.book_id, mark.generation, mark.kind, mark.id
            """) { statement in
            var recovered: [ReaderRecoveredMark] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return recovered
                case SQLITE_ROW:
                    guard let bookID = text(statement, 0), let kindName = text(statement, 2),
                          let kind = ReaderRecordKind(rawValue: kindName), let id = text(statement, 3),
                          let payload = data(statement, 4) else { throw failure }
                    let scope = ReaderBookGeneration(bookID: bookID, number: Int(sqlite3_column_int64(statement, 1)))
                    recovered.append(.init(scope: scope, kind: kind, id: id, payload: payload,
                                           bookTitle: text(statement, 5)))
                default: throw failure
                }
            }
        }
    }

    func hasRecoveredMarks() throws -> Bool {
        try withStatement("SELECT EXISTS(SELECT 1 FROM reader_recovered_marks)") { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
            return sqlite3_column_int(statement, 0) != 0
        }
    }

    func recoveredMarkPayload(_ note: ReaderRecoveredNote) throws -> Data? {
        try withRecoveredMark(note, sql: """
            SELECT payload FROM reader_recovered_marks
            WHERE book_id = ?1 AND generation = ?2 AND kind = ?3 AND id = ?4
            """) { statement in
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return data(statement, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func removeRecoveredMark(_ note: ReaderRecoveredNote) throws {
        try withRecoveredMark(note, sql: """
            DELETE FROM reader_recovered_marks WHERE book_id = ?1 AND generation = ?2 AND kind = ?3 AND id = ?4
            """) { statement in
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        try withStatement("""
            DELETE FROM reader_recovered_book_titles WHERE book_id = ?1 AND generation = ?2
                AND NOT EXISTS (
                    SELECT 1 FROM reader_recovered_marks WHERE book_id = ?1 AND generation = ?2
                )
            """) { statement in
            try bind(note.scope.bookID, at: 1, statement)
            guard sqlite3_bind_int64(statement, 2, Int64(note.scope.number)) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func withRecoveredMark<Result>(_ note: ReaderRecoveredNote, sql: String,
                                           _ action: (OpaquePointer) throws -> Result) throws -> Result {
        try withStatement(sql) { statement in
            try bind(note.scope.bookID, at: 1, statement)
            guard sqlite3_bind_int64(statement, 2, Int64(note.scope.number)) == SQLITE_OK else { throw failure }
            try bind(note.kind.rawValue, at: 3, statement)
            try bind(note.recordID, at: 4, statement)
            return try action(statement)
        }
    }

    private func applyBookClosure(_ closure: ReaderBookClosure) throws {
        let scope = closure.scope
        guard scope.isValid else { throw ReaderFailure.invalidCloudData }
        try withStatement("INSERT OR IGNORE INTO reader_book_closures (book_id, generation) VALUES (?1, ?2)") {
            try bind(scope.bookID, at: 1, $0)
            guard sqlite3_bind_int64($0, 2, Int64(scope.number)) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE
            else { throw failure }
        }
        guard sqlite3_changes(connection) > 0 else { return }
        try withStatement("DELETE FROM reader_legacy_cloud_assets WHERE book_id = ?1") { statement in
            try bind(scope.bookID, at: 1, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        let book = try read(.book, id: scope.bookID, as: ReaderBook.self)
        if let edit = try pendingPDFEdits(for: scope.bookID).first, edit.scope.number <= scope.number {
            try finishPDFEdit(edit)
        }
        try queueClosedOriginal(scope, format: closure.format)
        for record in try backupRecords() {
            let change = ReaderPendingChange(kind: record.kind, id: record.id, version: "", payload: record.payload)
            guard let item = try change.scope(), item.bookID == scope.bookID, item.number <= scope.number
            else { continue }
            if record.kind == .book, item != scope {
                let book = try JSONDecoder().decode(ReaderBook.self, from: record.payload)
                try queueClosedOriginal(item, format: book.format)
            } else if record.kind == .epubRevision {
                let edition = try JSONDecoder().decode(ReaderDerivedEPUB.self, from: record.payload)
                try queueClosedFile(.init(kind: .derivedEPUB, filename: "\(edition.file.fingerprint).epub",
                                          fingerprint: edition.file.fingerprint))
            } else if record.kind == .pdfRevision {
                let revision = try JSONDecoder().decode(ReaderPDFRevision.self, from: record.payload)
                let hash = revision.file.fingerprint
                try queueClosedFile(.init(kind: .revision, filename: "\(hash).pdf", fingerprint: hash))
                try queueClosedFile(.init(kind: .recognition, filename: "\(hash).json", fingerprint: hash))
            }
            if (record.kind == .pdfMark || record.kind == .textMark),
               try pendingVersion(kind: record.kind, id: record.id) != nil {
                if let book, book.generation == item {
                    try withStatement("""
                        INSERT OR IGNORE INTO reader_recovered_book_titles (book_id, generation, title)
                        VALUES (?1, ?2, ?3)
                        """) { statement in
                        try bind(item.bookID, at: 1, statement)
                        guard sqlite3_bind_int64(statement, 2, Int64(item.number)) == SQLITE_OK else { throw failure }
                        try bind(book.title, at: 3, statement)
                        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
                    }
                }
                try withStatement("""
                    INSERT OR IGNORE INTO reader_recovered_marks (book_id, generation, kind, id, payload)
                    VALUES (?1, ?2, ?3, ?4, ?5)
                    """) { statement in
                    try bind(item.bookID, at: 1, statement)
                    guard sqlite3_bind_int64(statement, 2, Int64(item.number)) == SQLITE_OK else { throw failure }
                    try bind(record.kind.rawValue, at: 3, statement)
                    try bind(record.id, at: 4, statement)
                    try bind(record.payload, at: 5, statement)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
                }
            }
            try forgetRecord(kind: record.kind, id: record.id)
        }
        if try read(.book, id: scope.bookID, as: ReaderBook.self) == nil {
            try withStatement("DELETE FROM reader_web_appearance WHERE book_id = ?1") { statement in
                try bind(scope.bookID, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
    }

    private func queueClosedOriginal(_ scope: ReaderBookGeneration, format: ReaderFormat) throws {
        try queueClosedFile(.init(kind: .original, filename: "\(scope.originalFilenameStem).\(format.rawValue)",
                                  fingerprint: scope.bookID))
        if format == .pdf {
            try queueClosedFile(.init(kind: .recognition, filename: "\(scope.bookID).json", fingerprint: scope.bookID))
        }
        try clearClosedSearchIndex(scope, format: format)
    }

    private func queueClosedFile(_ file: ReaderClosedFile) throws {
        guard ReaderCloudMerge.isFingerprint(file.fingerprint) else { throw ReaderFailure.invalidCloudData }
        try withStatement("""
            INSERT OR IGNORE INTO reader_closed_files (kind, filename, fingerprint) VALUES (?1, ?2, ?3)
            """) { statement in
            try bind(file.kind.rawValue, at: 1, statement)
            try bind(file.filename, at: 2, statement)
            try bind(file.fingerprint, at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    func hasPendingClosedFiles() throws -> Bool {
        try withStatement("""
            SELECT EXISTS(SELECT 1 FROM reader_book_trash_files UNION ALL SELECT 1 FROM reader_closed_files)
            """) {
            guard sqlite3_step($0) == SQLITE_ROW else { throw failure }
            return sqlite3_column_int($0, 0) != 0
        }
    }

    private func closedFileReceipts() throws -> [ReaderClosedFile] {
        return try withStatement("SELECT kind, filename, fingerprint FROM reader_closed_files") { statement in
            var files: [ReaderClosedFile] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return files
                case SQLITE_ROW:
                    guard let type = text(statement, 0), let kind = ReaderClosedFile.Kind(rawValue: type),
                          let filename = text(statement, 1), !filename.contains("/"), !filename.contains("\\"),
                          filename != ".", filename != "..", let fingerprint = text(statement, 2)
                    else { throw failure }
                    files.append(.init(kind: kind, filename: filename, fingerprint: fingerprint))
                default: throw failure
                }
            }
        }
    }

    private func bookTrashReceipts() throws -> [(Int64, ReaderBookTrashFile)] {
        return try withStatement("SELECT id, payload FROM reader_book_trash_files ORDER BY id") { statement in
            var files: [(Int64, ReaderBookTrashFile)] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return files
                case SQLITE_ROW:
                    guard let payload = data(statement, 1) else { throw failure }
                    files.append((sqlite3_column_int64(statement, 0), try JSONDecoder().decode(ReaderBookTrashFile.self, from: payload)))
                default: throw failure
                }
            }
        }
    }


    private func clearAbandonedTrashClaims() throws {
        let pids = try withStatement("SELECT DISTINCT pid FROM reader_book_trash_claims") { statement in
            var pids = [pid_t]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return pids
                case SQLITE_ROW: pids.append(sqlite3_column_int(statement, 0))
                default: throw failure
                }
            }
        }
        for pid in pids where pid <= 0 || (kill(pid, 0) == -1 && errno == ESRCH) {
            try withStatement("DELETE FROM reader_book_trash_claims WHERE pid = ?") {
                guard sqlite3_bind_int($0, 1, pid) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
        }
    }

    private func trashClaim(_ fingerprint: String) throws -> Bool {
        try withStatement("""
            INSERT INTO reader_book_trash_claims (fingerprint, pid) VALUES (?, ?)
            ON CONFLICT(fingerprint) DO UPDATE SET pid = excluded.pid WHERE pid = excluded.pid
            """) {
            try bind(fingerprint, at: 1, $0)
            guard sqlite3_bind_int($0, 2, getpid()) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE else { throw failure }
            return sqlite3_changes(connection) == 1
        }
    }

    private func releaseTrashClaim(_ fingerprint: String) throws {
        try withStatement("DELETE FROM reader_book_trash_claims WHERE fingerprint = ? AND pid = ?") {
            try bind(fingerprint, at: 1, $0)
            guard sqlite3_bind_int($0, 2, getpid()) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    private func isRetainedTrashFile(_ fingerprint: String) throws -> Bool {
        try withStatement("""
            SELECT 1 FROM reader_records WHERE (kind = 'book' AND id = ?1)
                OR (kind IN ('pdfRevision', 'epubRevision') AND json_extract(CAST(payload AS TEXT), '$.file.fingerprint') = ?1)
            LIMIT 1
            """) {
            try bind(fingerprint, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
    }

    private func finishClosedFile(_ file: ReaderClosedFile) throws {
        try withStatement("DELETE FROM reader_closed_files WHERE kind = ? AND filename = ?") {
            try bind(file.kind.rawValue, at: 1, $0)
            try bind(file.filename, at: 2, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    private func finishBookTrash(_ id: Int64, _ file: ReaderBookTrashFile) throws {
        try withStatement("DELETE FROM reader_book_trash_files WHERE id = ?") {
            guard sqlite3_bind_int64($0, 1, id) == SQLITE_OK, sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
        if let managed = file.managedFile { try finishClosedFile(managed) }
    }

    private func isQueuedBookTrash(_ id: Int64, _ receipt: ReaderBookTrashFile) throws -> Bool {
        try withStatement("SELECT payload FROM reader_book_trash_files WHERE id = ?") {
            guard sqlite3_bind_int64($0, 1, id) == SQLITE_OK else { throw failure }
            switch sqlite3_step($0) {
            case SQLITE_DONE: return false
            case SQLITE_ROW:
                guard let payload = data($0, 0) else { throw failure }
                return try JSONDecoder().decode(ReaderBookTrashFile.self, from: payload) == receipt
            default: throw failure
            }
        }
    }

    func drainClosedFiles(protecting readers: Set<ReaderBookGeneration>,
                          trash: (ReaderBookTrashFile) throws -> Void,
                          remove: (ReaderClosedFile) throws -> Void) throws {
        let receipts = try bookTrashReceipts()
        let closedReaders = try readers.filter { try isClosed($0) }
        if !receipts.isEmpty {
            try transaction { try clearAbandonedTrashClaims() }
        }
        // Older receipts and remote closures may lack enough information to
        // distinguish their files from the ones still held by a reader.
        guard closedReaders.isSubset(of: Set(receipts.compactMap { $0.1.scope })) else { return }
        let readingFingerprints = Set(receipts.compactMap { _, file in
            file.scope.map(closedReaders.contains) == true ? file.identity.fingerprint : nil
        })
        var trashError: (any Error)?
        for (id, file) in receipts {
            try Task.checkCancellation()
            let fingerprint = file.identity.fingerprint
            if !closedReaders.isEmpty, file.scope == nil || readingFingerprints.contains(fingerprint) { continue }
            let claimed = try transaction {
                guard try isQueuedBookTrash(id, file), try readers.filter({ try isClosed($0) }) == closedReaders else { return false }
                if try isRetainedTrashFile(fingerprint) {
                    try finishBookTrash(id, file)
                    return false
                }
                return try trashClaim(fingerprint)
            }
            guard claimed else { continue }
            do {
                // SQLite stays writable while a system or provider coordinates the move.
                // The claim prevents another catalog writer from adding a reference.
                try trash(file)
                try transaction {
                    try finishBookTrash(id, file)
                    try releaseTrashClaim(fingerprint)
                }
            } catch {
                try? releaseTrashClaim(fingerprint)
                if error is CancellationError { throw error }
                if trashError == nil { trashError = error }
            }
        }
        if closedReaders.isEmpty, try !closedFileReceipts().isEmpty {
            try transaction {
                guard try readers.allSatisfy({ try !isClosed($0) }) else { return }
                let pending = try closedFileReceipts()
                let managedTrash = Set(try bookTrashReceipts().compactMap { $0.1.managedFile })
                for file in pending where !managedTrash.contains(file) {
                    try Task.checkCancellation()
                    let removable: Bool
                    switch file.kind {
                    case .original, .pendingPDFEdit: removable = true
                    case .derivedEPUB, .revision, .recognition: removable = try !isRetainedTrashFile(file.fingerprint)
                    }
                    if removable {
                        try remove(file)
                        if file.kind == .recognition { try clearPDFRecognition(file.fingerprint) }
                    }
                    try finishClosedFile(file)
                }
            }
        }
        if let trashError { throw trashError }
    }

    private func forgetRecord(kind: ReaderRecordKind, id: String) throws {
        for table in ["reader_records", "reader_outbox", "reader_cloud_base", "reader_cloud_values", "reader_cloud_submissions"] {
            try withStatement("DELETE FROM \(table) WHERE kind = ?1 AND id = ?2") {
                try bind(kind.rawValue, at: 1, $0)
                try bind(id, at: 2, $0)
                guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
        }
    }
}

extension ReaderDatabase {
    private static let noteSearchCorpus = "1:personal-notes"

    private func discardRetiredNoteSearchRows(_ ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try withStatement("DELETE FROM reader_note_link_index WHERE revision = ?1") { statement in
            for id in ids {
                try bind(id, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_reset(statement) == SQLITE_OK else { throw failure }
            }
        }
        let prepared = try withStatement("SELECT 1 FROM sqlite_master WHERE name = 'reader_note_search_revisions'") {
            sqlite3_step($0) == SQLITE_ROW
        }
        guard prepared else { return }
        for table in ["reader_search_passages", "reader_search_units", "reader_note_search_revisions"] {
            let condition = table == "reader_note_search_revisions"
                ? "revision = ?1 OR revision GLOB ?2"
                : "corpus = ?3 AND unit IN (SELECT unit FROM reader_note_search_revisions WHERE revision = ?1 OR revision GLOB ?2)"
            try withStatement("DELETE FROM \(table) WHERE \(condition)") { statement in
                if table != "reader_note_search_revisions" { try bind(Self.noteSearchCorpus, at: 3, statement) }
                for id in ids {
                    try bind(id, at: 1, statement)
                    try bind("*:\(id):*", at: 2, statement)
                    guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_reset(statement) == SQLITE_OK else { throw failure }
                }
            }
        }
    }

    func noteLinkIndex(for revision: ReaderNoteRevision) throws -> ReaderNoteLinkIndex {
        let saved: ReaderNoteLinkIndex? = try withStatement("""
            SELECT payload FROM reader_note_link_index WHERE note = ?1 AND revision = ?2 AND digest = ?3 AND format = \(ReaderNoteLinkIndex.cacheVersion)
            """) { statement in
            try bind(revision.noteID.uuidString, at: 1, statement)
            try bind(revision.id.uuidString, at: 2, statement)
            try bind(revision.sourceDigest, at: 3, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return data(statement, 0).flatMap { try? JSONDecoder().decode(ReaderNoteLinkIndex.self, from: $0) }
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
        if let saved { return saved }
        let index = ReaderNoteLinkIndex(revision)
        try withStatement("""
            INSERT OR REPLACE INTO reader_note_link_index (note, revision, digest, format, payload)
            VALUES (?1, ?2, ?3, \(ReaderNoteLinkIndex.cacheVersion), ?4)
            """) { statement in
            try bind(revision.noteID.uuidString, at: 1, statement)
            try bind(revision.id.uuidString, at: 2, statement)
            try bind(revision.sourceDigest, at: 3, statement)
            try bind(JSONEncoder().encode(index), at: 4, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        return index
    }

    private func clearClosedSearchIndex(_ scope: ReaderBookGeneration, format: ReaderFormat) throws {
        let exists = try withStatement("SELECT 1 FROM sqlite_master WHERE name = 'reader_search_passages'") {
            sqlite3_step($0) == SQLITE_ROW
        }
        guard exists else { return }
        let hash = String(repeating: "?", count: 64)
        let corpus = ReaderSearchDocument(bookID: scope.bookID, fingerprint: hash, format: format,
                                          generation: scope.number)
        try deleteSearchIndexes(matching: corpus.matchingVersions)
    }

    private func deleteSearchIndexes(matching pattern: String) throws {
        for table in ["reader_search_passages", "reader_search_units"] {
            try withStatement("DELETE FROM \(table) WHERE corpus GLOB ?1") { statement in
                try bind(pattern, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
    }

    private func prepareSearchSchema() throws {
        if searchSchemaReady { return }
        try transaction {
            try execute("""
                CREATE TABLE IF NOT EXISTS reader_search_units (
                    corpus TEXT NOT NULL,
                    unit INTEGER NOT NULL,
                    PRIMARY KEY (corpus, unit)
                );
                CREATE TABLE IF NOT EXISTS reader_search_passages (
                    id INTEGER PRIMARY KEY,
                    corpus TEXT NOT NULL,
                    unit INTEGER NOT NULL,
                    passage INTEGER NOT NULL,
                    original BLOB NOT NULL,
                    normalized TEXT NOT NULL,
                    layout_removals BLOB,
                    pdf_geometry BLOB,
                    UNIQUE (corpus, unit, passage)
                );
                CREATE TABLE IF NOT EXISTS reader_note_search_revisions (
                    unit INTEGER PRIMARY KEY,
                    revision TEXT NOT NULL UNIQUE
                );
                CREATE VIRTUAL TABLE IF NOT EXISTS reader_search_words USING fts5(
                    normalized, content = 'reader_search_passages', content_rowid = 'id',
                    tokenize = 'unicode61'
                );
                CREATE VIRTUAL TABLE IF NOT EXISTS reader_search_substrings USING fts5(
                    normalized, content = 'reader_search_passages', content_rowid = 'id',
                    tokenize = 'trigram case_sensitive 1'
                );
                CREATE TRIGGER IF NOT EXISTS reader_search_insert AFTER INSERT ON reader_search_passages BEGIN
                    INSERT INTO reader_search_words(rowid, normalized) VALUES (new.id, new.normalized);
                    INSERT INTO reader_search_substrings(rowid, normalized) VALUES (new.id, new.normalized);
                END;
                CREATE TRIGGER IF NOT EXISTS reader_search_delete AFTER DELETE ON reader_search_passages BEGIN
                    INSERT INTO reader_search_words(reader_search_words, rowid, normalized)
                    VALUES ('delete', old.id, old.normalized);
                    INSERT INTO reader_search_substrings(reader_search_substrings, rowid, normalized)
                    VALUES ('delete', old.id, old.normalized);
                END;
                """)
            for column in ["layout_removals", "pdf_geometry"] {
                let exists = try withStatement("SELECT 1 FROM pragma_table_info('reader_search_passages') WHERE name = ?1") { statement in
                    try bind(column, at: 1, statement)
                    switch sqlite3_step(statement) {
                    case SQLITE_ROW: return true
                    case SQLITE_DONE: return false
                    default: throw failure
                    }
                }
                if !exists { try execute("ALTER TABLE reader_search_passages ADD COLUMN \(column) BLOB") }
            }
        }
        searchSchemaReady = true
    }

    func indexedSearchUnits(for document: ReaderSearchDocument) throws -> Set<Int> {
        try prepareSearchSchema()
        return try withStatement("SELECT unit FROM reader_search_units WHERE corpus = ?1") { statement in
            try bind(document.key, at: 1, statement)
            var units = Set<Int>()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return units
                case SQLITE_ROW: units.insert(Int(sqlite3_column_int64(statement, 0)))
                default: throw failure
                }
            }
        }
    }

    func indexSearchUnit(_ unit: Int, passages: [ReaderSearchPassage], in document: ReaderSearchDocument) throws {
        try prepareSearchSchema()
        try transaction {
            guard try !isClosed(.init(bookID: document.bookID, number: document.generation))
            else { throw ReaderFailure.missingBook }
            try writeSearchUnit(unit, passages: passages, corpus: document.key)
        }
    }

    private func writeSearchUnit(_ unit: Int, passages: [ReaderSearchPassage], corpus: String) throws {
        try withStatement("INSERT OR IGNORE INTO reader_search_units (corpus, unit) VALUES (?1, ?2)") { statement in
            try bind(corpus, at: 1, statement)
            try bindSearchInteger(unit, at: 2, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
        guard sqlite3_changes(connection) != 0 else { return }
        try withStatement("""
            INSERT INTO reader_search_passages (corpus, unit, passage, original, normalized, layout_removals, pdf_geometry)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            """) { statement in
            try bind(corpus, at: 1, statement)
            try bindSearchInteger(unit, at: 2, statement)
            for (passage, source) in passages.enumerated() {
                try Task.checkCancellation()
                let normalized = ReaderSearchText.normalize(source.text, removingLayout: source.layoutRemovals)
                guard !normalized.isEmpty else { continue }
                try bindSearchInteger(passage, at: 3, statement)
                try bind(Data(source.text.utf8), at: 4, statement)
                try bind(normalized, at: 5, statement)
                let layout = source.layoutRemovals.isEmpty ? nil : try JSONEncoder().encode(source.layoutRemovals)
                try bindOptional(layout, at: 6, statement)
                try bindOptional(source.pdfGeometry.map { try JSONEncoder().encode($0) }, at: 7, statement)
                guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_reset(statement) == SQLITE_OK
                else { throw failure }
            }
        }
    }

    func clearSearchIndex(for document: ReaderSearchDocument) throws {
        try prepareSearchSchema()
        try transaction { try deleteSearchIndexes(matching: document.matchingVersions) }
    }

    func pdfSearchPages(_ query: String, in document: ReaderSearchDocument,
                        options: ReaderSearchOptions) throws -> ReaderPDFMatchSummary<Int, ReaderSearchHit> {
        try prepareSearchSchema()
        var pages = ReaderPDFMatchSummary<Int, ReaderSearchHit>()
        try scanSearchPassages(query, corpus: document.key, unit: nil) { unit, passage, source in
            _ = ReaderSearchText.hits(in: source.text, normalizedQuery: query, unit: unit, passage: passage,
                                      limit: .max, removingLayout: source.layoutRemovals, pdfGeometry: source.pdfGeometry, options: options) { hit in
                pages.record(hit, on: unit)
                return false
            }
            return true
        }
        return pages
    }

    func searchIndexedText(_ query: String, in document: ReaderSearchDocument,
                           unit: Int?, limit: Int, firstInPassage: Bool = false,
                           options: ReaderSearchOptions = .init()) throws -> [ReaderSearchHit] {
        guard !query.isEmpty, limit > 0 else { return [] }
        try prepareSearchSchema()
        var hits: [ReaderSearchHit] = []
        try scanSearchPassages(query, corpus: document.key, unit: unit) { unit, passage, source in
            hits += ReaderSearchText.hits(in: source.text, normalizedQuery: query, unit: unit, passage: passage,
                                          limit: firstInPassage ? 1 : limit - hits.count,
                                          removingLayout: source.layoutRemovals, pdfGeometry: source.pdfGeometry, options: options)
            return hits.count < limit
        }
        return hits
    }

    func searchPersonalNotes(_ query: String, revisions: [ReaderNoteRevision],
                             visible: Set<UUID>) throws -> [ReaderNoteSearchHit] {
        guard !visible.isEmpty else { return [] }
        try prepareSearchSchema()
        return try transaction {
            try execute("CREATE TEMP TABLE IF NOT EXISTS reader_note_search_scope (unit INTEGER PRIMARY KEY)")
            try execute("DELETE FROM reader_note_search_scope")
            let attachments = try read(.noteAttachment, as: ReaderNoteAttachment.self)
            let byID = Dictionary(uniqueKeysWithValues: attachments.map { ($0.id, $0) })
            // Keep keys for hidden notes so changing scope doesn't discard their index.
            var keys: [UUID: String] = [:]
            var referencesByRevision: [UUID: [ReaderNoteAttachmentReference]] = [:]
            for revision in revisions {
                try Task.checkCancellation()
                let references = ReaderNoteAttachmentReference.read(revision.markdown)
                if !references.isEmpty, visible.contains(revision.id) {
                    referencesByRevision[revision.id] = references
                }
                let stamps = references.compactMap { byID[$0.id]?.revision.id.uuidString }.sorted().joined(separator: ".")
                keys[revision.id] = "3:\(revision.id.uuidString):\(stamps)"
            }
            let units = try pruneNoteSearchRevisions(keeping: Set(keys.values))
            var visibleUnits: [Int: (ReaderNoteRevision, [ReaderNoteAttachmentReference])] = [:]
            try withStatement("INSERT INTO reader_note_search_scope (unit) VALUES (?1)") { scope in
                for revision in revisions where visible.contains(revision.id) {
                    try Task.checkCancellation()
                    guard let key = keys[revision.id] else { throw failure }
                    let references = referencesByRevision[revision.id] ?? []
                    let unit = try units[key] ?? indexNoteSearchRevision(key, passages: revision.searchPassages(
                        references: references, attachments: byID))
                    visibleUnits[unit] = (revision, references)
                    try bindSearchInteger(unit, at: 1, scope)
                    guard sqlite3_step(scope) == SQLITE_DONE, sqlite3_reset(scope) == SQLITE_OK else { throw failure }
                }
            }
            guard !query.isEmpty else { return [] } // Index-only pass.
            var results: [ReaderNoteSearchHit] = []
            var included = Set<ReaderNoteSearchHit.ID>()
            try scanSearchPassages(query, corpus: Self.noteSearchCorpus, unit: nil, visibleNotesOnly: true) { unit, passage, source in
                if let (revision, references) = visibleUnits[unit],
                   let match = ReaderSearchText.hits(in: source.text, normalizedQuery: query, unit: unit, passage: passage, limit: 1).first,
                   let hit = ReaderNoteSearchHit(match, revision: revision, references: references), included.insert(hit.id).inserted {
                    results.append(hit)
                }
                return true
            }
            return results
        }
    }

    private func pruneNoteSearchRevisions(keeping active: Set<String>) throws -> [String: Int] {
        var units: [String: Int] = [:]
        var retired: [Int] = []
        try withStatement("SELECT unit, revision FROM reader_note_search_revisions") { statement in
            while true {
                try Task.checkCancellation()
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return
                case SQLITE_ROW:
                    let unit = Int(sqlite3_column_int64(statement, 0))
                    if let id = text(statement, 1), active.contains(id) {
                        units[id] = unit
                    } else {
                        retired.append(unit)
                    }
                default: throw failure
                }
            }
        }
        guard !retired.isEmpty else { return units }
        try withStatement("DELETE FROM reader_note_search_revisions WHERE unit = ?1") { statement in
            for unit in retired {
                try Task.checkCancellation()
                try bindSearchInteger(unit, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_reset(statement) == SQLITE_OK else { throw failure }
            }
        }
        for table in ["reader_search_passages", "reader_search_units"] {
            try withStatement("""
                DELETE FROM \(table) WHERE corpus = ?1 AND unit NOT IN (SELECT unit FROM reader_note_search_revisions)
                """) { statement in
                try bind(Self.noteSearchCorpus, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
        return units
    }

    private func indexNoteSearchRevision(_ revisionKey: String, passages: [String]) throws -> Int {
        let unit = try withStatement("INSERT INTO reader_note_search_revisions (revision) VALUES (?1)") { statement in
            try bind(revisionKey, at: 1, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            return Int(sqlite3_last_insert_rowid(connection))
        }
        try writeSearchUnit(unit, passages: passages.map { ReaderSearchPassage(text: $0) }, corpus: Self.noteSearchCorpus)
        return unit
    }

    private func scanSearchPassages(_ query: String, corpus: String, unit: Int?, visibleNotesOnly: Bool = false,
                                    visit: (Int, Int, ReaderSearchPassage) -> Bool) throws {
        let longQuery = query.unicodeScalars.count >= 3
        let candidate = longQuery ? """
            id IN (
                SELECT reader_search_substrings.rowid FROM reader_search_substrings
                JOIN reader_search_passages AS candidate ON candidate.id = reader_search_substrings.rowid
                WHERE reader_search_substrings MATCH ?3 AND candidate.corpus = ?1
                    AND (?2 IS NULL OR candidate.unit = ?2)
                UNION
                SELECT reader_search_words.rowid FROM reader_search_words
                JOIN reader_search_passages AS candidate ON candidate.id = reader_search_words.rowid
                WHERE reader_search_words MATCH ?3 AND candidate.corpus = ?1
                    AND (?2 IS NULL OR candidate.unit = ?2)
            )
            """ : "instr(normalized, ?3) > 0"
        let scope = visibleNotesOnly ? "unit IN (SELECT unit FROM reader_note_search_scope) AND ?2 IS NULL"
            : unit == nil ? "?2 IS NULL" : "unit = ?2"
        try withStatement("""
            SELECT unit, passage, original, layout_removals, pdf_geometry FROM reader_search_passages
            WHERE corpus = ?1 AND \(scope) AND \(candidate)
            ORDER BY unit, passage
            """) { statement in
            try bind(corpus, at: 1, statement)
            if let unit { try bindSearchInteger(unit, at: 2, statement) }
            try bind(longQuery ? ReaderSearchText.quotedFTS(query) : query, at: 3, statement)
            while true {
                try Task.checkCancellation()
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return
                case SQLITE_ROW:
                    guard let original = data(statement, 2), let text = String(data: original, encoding: .utf8)
                    else { throw failure }
                    let removals = try data(statement, 3).map { try JSONDecoder().decode([Range<Int>].self, from: $0) } ?? []
                    let geometry = try data(statement, 4).map { try JSONDecoder().decode(ReaderPDFSearchGeometry.self, from: $0) }
                    let source = ReaderSearchPassage(text: text, layoutRemovals: removals, pdfGeometry: geometry)
                    if !visit(Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)), source) {
                        return
                    }
                default: throw failure
                }
            }
        }
    }

    private func bindSearchInteger(_ value: Int, at index: Int32, _ statement: OpaquePointer) throws {
        guard sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK else { throw failure }
    }
}

// Knowledge membership is account-local. Only references are stored here.
// Never enqueue this table as a cloud record or copy source bodies into it.
extension ReaderDatabase {
    func paraGroups() throws -> [ReaderPARA.Group] {
        try withStatement("""
            SELECT g.id, g.definition, m.member_key
            FROM reader_workflow_collections g LEFT JOIN reader_workflow_members m ON g.id = m.collection_id
            ORDER BY g.id, m.position
            """) { statement in
            var groups = [ReaderPARA.Group]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return groups.sorted { $0.details.updated > $1.details.updated }
                case SQLITE_ROW:
                    guard let key = text(statement, 0) else { throw failure }
                    if groups.last?.id.uuidString != key {
                        guard let bytes = data(statement, 1) else { throw failure }
                        let details = try JSONDecoder().decode(ReaderPARA.Details.self, from: bytes)
                        guard details.id.uuidString == key else { throw failure }
                        groups.append(.init(details: details))
                    }
                    if let key = text(statement, 2) {
                        guard let member = ReaderPARA.Member(key: key) else { throw failure }
                        groups[groups.count - 1].members.append(member)
                    }
                default: throw failure
                }
            }
        }
    }

    // Called inside the same transaction as the version and membership checks.
    func writePARA(_ group: ReaderPARA.Group) throws {
        let key = group.id.uuidString
        try withStatement("""
            INSERT INTO reader_workflow_collections(id, definition) VALUES (?, ?)
            ON CONFLICT(id) DO UPDATE SET definition = excluded.definition
            """) {
            try bind(key, at: 1, $0)
            try bind(JSONEncoder().encode(group.details), at: 2, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
        try withStatement("DELETE FROM reader_workflow_members WHERE collection_id = ?") {
            try bind(key, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
        try withStatement("INSERT INTO reader_workflow_members(collection_id, member_key, position) VALUES (?, ?, ?)") { statement in
            for (index, member) in group.members.enumerated() {
                try Task.checkCancellation()
                sqlite3_reset(statement)
                try bind(key, at: 1, statement)
                try bind(member.key, at: 2, statement)
                guard sqlite3_bind_int64(statement, 3, Int64(index)) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
    }

    // Local to the account database. These entries never become sync records.
    private func prepareKnowledgeState() throws {
        try execute("CREATE TABLE IF NOT EXISTS reader_knowledge_state (key TEXT PRIMARY KEY, payload BLOB NOT NULL)")
    }

    func knowledgeState<T: Decodable>(_ key: String, as type: T.Type) throws -> T? {
        try prepareKnowledgeState()
        return try withStatement("SELECT payload FROM reader_knowledge_state WHERE key=?") { statement in
            try bind(key, at: 1, statement)
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW, let bytes = data(statement, 0) else { throw failure }
            return try JSONDecoder().decode(type, from: bytes)
        }
    }

    func putKnowledgeState<T: Encodable>(_ key: String, _ value: T) throws {
        try prepareKnowledgeState()
        try withStatement("INSERT OR REPLACE INTO reader_knowledge_state VALUES (?,?)") {
            try bind(key, at: 1, $0)
            try bind(try JSONEncoder().encode(value), at: 2, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    private func prepareKnowledgeSources() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_web_snapshots (
                id TEXT PRIMARY KEY, title TEXT NOT NULL, address TEXT NOT NULL, body BLOB NOT NULL,
                captured REAL NOT NULL, fetched INTEGER NOT NULL
            )
            """)
        try execute("CREATE TABLE IF NOT EXISTS reader_confirmed_results (revision TEXT PRIMARY KEY)")
    }

    func registerResult(_ revision: UUID) throws {
        try prepareKnowledgeSources()
        try withStatement("INSERT OR IGNORE INTO reader_confirmed_results VALUES (?)") {
            try bind(revision.uuidString, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func confirmedResults() throws -> Set<UUID> {
        try prepareKnowledgeSources()
        return try withStatement("SELECT revision FROM reader_confirmed_results") { statement in
            var ids = Set<UUID>()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return ids
                case SQLITE_ROW:
                    guard let id = UUID(uuidString: text(statement, 0) ?? "") else { throw failure }
                    ids.insert(id)
                default: throw failure
                }
            }
        }
    }

    // Separate links leave pre-existing snapshots as independent roots, even at the same URL.
    private func prepareSnapshotLinks() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_web_revisions (
                child TEXT PRIMARY KEY NOT NULL, parent TEXT NOT NULL, entry TEXT NOT NULL
            )
            """)
    }

    func linkSnapshot(_ child: UUID, to parent: UUID, entry: UUID) throws {
        try prepareSnapshotLinks()
        try withStatement("INSERT INTO reader_web_revisions (child,parent,entry) VALUES (?,?,?)") {
            try bind(child.uuidString, at: 1, $0)
            try bind(parent.uuidString, at: 2, $0)
            try bind(entry.uuidString, at: 3, $0)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func snapshotParent(_ child: UUID, entry: UUID? = nil) throws -> UUID? {
        try prepareSnapshotLinks()
        return try withStatement("SELECT parent,entry FROM reader_web_revisions WHERE child=?") {
            try bind(child.uuidString, at: 1, $0)
            switch sqlite3_step($0) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let parent = UUID(uuidString: text($0, 0) ?? ""),
                      let owner = UUID(uuidString: text($0, 1) ?? "") else { throw failure }
                return entry == nil || entry == owner ? parent : nil
            default: throw failure
            }
        }
    }

    func insertSnapshot(_ page: ReaderWebSnapshot) throws {
        try prepareKnowledgeSources()
        if let extract = page.extract { try putKnowledgeState("extract." + page.id.uuidString, extract) }
        try withStatement("INSERT INTO reader_web_snapshots (id,title,address,body,captured,fetched) VALUES (?,?,?,?,?,?)") {
            try bind(page.id.uuidString, at: 1, $0)
            try bind(page.title, at: 2, $0)
            try bind(page.url.absoluteString, at: 3, $0)
            try bind(Data(page.text.utf8), at: 4, $0)
            guard sqlite3_bind_double($0, 5, page.captured.timeIntervalSince1970) == SQLITE_OK,
                  sqlite3_bind_int($0, 6, page.fetched ? 1 : 0) == SQLITE_OK,
                  sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func indexWeb(_ page: ReaderWebSnapshot, revision: String) throws {
        try prepareSearchSchema()
        let key = "web:" + revision
        try transaction {
            try writeSearchUnit(0, passages: [.init(text: page.text)], corpus: key)
        }
    }

    func webHits(_ page: ReaderWebSnapshot, revision: String, query: String) throws -> [ReaderSearchHit] {
        try indexWeb(page, revision: revision)
        let key = "web:" + revision
        var hits = [ReaderSearchHit]()
        try scanSearchPassages(query, corpus: key, unit: 0) { _, _, source in
            hits = ReaderSearchText.hits(in: source.text, normalizedQuery: query, unit: 0, passage: 0, limit: 12)
            return false
        }
        return hits
    }

    func matchingSnapshot(_ page: ReaderWebSnapshot) throws -> ReaderWebSnapshot? {
        try prepareKnowledgeSources()
        return try withStatement("SELECT id FROM reader_web_snapshots WHERE address=? AND body=? ORDER BY captured DESC") {
            try bind(page.url.absoluteString, at: 1, $0)
            try bind(Data(page.text.utf8), at: 2, $0)
            while true {
                switch sqlite3_step($0) {
                case SQLITE_ROW:
                    guard let id = UUID(uuidString: text($0, 0) ?? "") else { throw failure }
                    let old = try snapshot(id)
                    if old.extract == page.extract { return old }
                case SQLITE_DONE: return nil
                default: throw failure
                }
            }
        }
    }

    func snapshotItems() throws -> [ReaderKnowledgeItem] {
        try prepareKnowledgeSources()
        return try withStatement("SELECT id,title,captured FROM reader_web_snapshots") { statement in
            var items = [ReaderKnowledgeItem]()
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return items
                case SQLITE_ROW:
                    guard let id = UUID(uuidString: text(statement, 0) ?? ""), let title = text(statement, 1) else { throw failure }
                    let date = Date(timeIntervalSince1970: sqlite3_column_double(statement, 2))
                    let extract = try knowledgeState("extract." + id.uuidString, as: ReaderWebSnapshot.Extract.self)
                    let kind = extract.map { "段落 · 偏移 \($0.offset)" } ?? "网页"
                    items.append(.init(id: .web(id), title: "\(kind) · \(title) · \(date.formatted())"))
                default: throw failure
                }
            }
        }
    }

    func snapshot(_ id: UUID) throws -> ReaderWebSnapshot {
        try prepareKnowledgeSources()
        let extract = try knowledgeState("extract." + id.uuidString, as: ReaderWebSnapshot.Extract.self)
        return try withStatement("SELECT address,title,body,captured,fetched FROM reader_web_snapshots WHERE id=?") {
            try bind(id.uuidString, at: 1, $0)
            guard sqlite3_step($0) == SQLITE_ROW, let address = text($0, 0), let title = text($0, 1),
                  let bytes = data($0, 2), let body = String(data: bytes, encoding: .utf8) else { throw failure }
            var page = try ReaderWebSnapshot(id: id, address: address, title: title, text: body,
                captured: Date(timeIntervalSince1970: sqlite3_column_double($0, 3)), fetched: sqlite3_column_int($0, 4) == 1)
            page.extract = extract
            return page
        }
    }

    func knowledgeBases() throws -> [ReaderKnowledgeBase] {
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_knowledge_bases (
                id TEXT PRIMARY KEY NOT NULL, definition BLOB NOT NULL
            )
            """)
        return try withStatement("SELECT id, definition FROM reader_knowledge_bases ORDER BY rowid DESC") { statement in
            var bases: [ReaderKnowledgeBase] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return bases
                case SQLITE_ROW:
                    guard let bytes = data(statement, 1) else { throw failure }
                    let base = try JSONDecoder().decode(ReaderKnowledgeBase.self, from: bytes)
                    guard base.id.uuidString == text(statement, 0), base.revision >= 0, base.revision < Int.max,
                          Set(base.entries.map(\.member)).count == base.entries.count else { throw failure }
                    bases.append(base)
                default: throw failure
                }
            }
        }
    }

    func writeKnowledge(_ base: ReaderKnowledgeBase?, id: UUID) throws {
        let sql = base == nil ? "DELETE FROM reader_knowledge_bases WHERE id = ?" :
            "INSERT OR REPLACE INTO reader_knowledge_bases (id, definition) VALUES (?, ?)"
        try withStatement(sql) {
            try bind(id.uuidString, at: 1, $0)
            if let base { try bind(JSONEncoder().encode(base), at: 2, $0) }
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    // In-flight work is checkpointed as paused. No worker survives process exit.
    private func prepareKnowledgeJobs() throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS reader_knowledge_jobs (
                corpus TEXT PRIMARY KEY, failed INTEGER NOT NULL
            )
            """)
    }

    func knowledgeCheckpoint(_ doc: ReaderSearchDocument, failed: Bool?) throws {
        try prepareKnowledgeJobs()
        let sql = failed == nil ? "DELETE FROM reader_knowledge_jobs WHERE corpus=?" :
            "INSERT OR REPLACE INTO reader_knowledge_jobs (corpus,failed) VALUES (?,?)"
        try withStatement(sql) {
            try bind(doc.key, at: 1, $0)
            if let failed { try bindSearchInteger(failed ? 1 : 0, at: 2, $0) }
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func knowledgeCoverage(_ doc: ReaderSearchDocument, total: Int, running: Bool,
                           ocr: Set<Int>, wholeOCR: Set<Int>) throws -> ReaderKnowledgeCoverage {
        try prepareKnowledgeJobs()
        try prepareSearchSchema()
        var processed = 0
        var textUnits = Set<Int>()
        try withStatement("""
            SELECT u.unit, EXISTS(SELECT 1 FROM reader_search_passages p WHERE p.corpus=u.corpus AND p.unit=u.unit)
            FROM reader_search_units u WHERE u.corpus=?1 AND u.unit>=0 AND u.unit<?2
            """) { statement in
            try bind(doc.key, at: 1, statement)
            try bindSearchInteger(total, at: 2, statement)
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return
                case SQLITE_ROW:
                    processed += 1
                    if sqlite3_column_int(statement, 1) != 0 { textUnits.insert(Int(sqlite3_column_int64(statement, 0))) }
                default: throw failure
                }
            }
        }
        let searchable = textUnits.union(ocr).count
        let state: ReaderKnowledgeCoverage.State
        if processed == total {
            state = searchable == 0 ? .empty : textUnits.union(wholeOCR).count == total ? .ready : .partial
        } else if running {
            state = .running
        } else {
            state = try withStatement("SELECT failed FROM reader_knowledge_jobs WHERE corpus=?") {
                try bind(doc.key, at: 1, $0)
                switch sqlite3_step($0) {
                case SQLITE_ROW: return sqlite3_column_int($0, 0) == 1 ? .failed : .paused
                case SQLITE_DONE: return searchable > 0 ? .partial : .pending
                default: throw failure
                }
            }
        }
        return .init(state: state, revision: doc.key, processed: processed, searchable: searchable, total: total,
                     ocrPages: ocr.count, wholeOCRPages: wholeOCR.count)
    }

    func knowledgePassage(in document: ReaderSearchDocument, unit: Int, passage: Int) throws -> String? {
        try prepareSearchSchema()
        return try withStatement("SELECT original FROM reader_search_passages WHERE corpus = ? AND unit = ? AND passage = ?") {
            try bind(document.key, at: 1, $0)
            try bindSearchInteger(unit, at: 2, $0)
            try bindSearchInteger(passage, at: 3, $0)
            guard sqlite3_step($0) == SQLITE_ROW, let bytes = data($0, 0) else { return nil }
            return String(data: bytes, encoding: .utf8)
        }
    }
}
