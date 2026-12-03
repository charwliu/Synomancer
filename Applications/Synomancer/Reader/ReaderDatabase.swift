import Foundation
import SQLite3

enum ReaderRecordKind: String, Codable, Sendable {
    case book, collection, membership, bookmark, pdfMark, textMark, pdfRevision, bookClosure
}

struct ReaderPendingChange: Equatable, Sendable {
    let kind: ReaderRecordKind
    let id: String
    let version: String
    let payload: Data?
}

struct ReaderCloudUpload: Sendable {
    let systemFields: Data?
}

final class ReaderDatabase {
    private let connection: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var searchSchemaReady = false

    init(url: URL) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw ReaderFailure.storage(String(localized: "Could not open the book library."))
        }
        connection = handle
        sqlite3_busy_timeout(handle, 5_000)
        try execute("PRAGMA journal_mode = WAL")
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
            """)
    }

    deinit { sqlite3_close(connection) }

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
        try pendingVersion(kind: .book, id: id) == nil
            && cloudSystemFields(kind: .book, id: id)?.isEmpty == false
    }

    func uploadedReadingFiles() throws -> (books: Set<String>, revisions: Set<String>) {
        try withStatement("""
            SELECT kind, id FROM reader_cloud_base
            WHERE kind IN ('book', 'pdfRevision') AND length(system_fields) > 0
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

    func updateTextMark(_ id: String, note: String, color: ReaderTextMark.Color) throws {
        guard let previous = try recordPayload(table: "reader_records", kind: .textMark, id: id),
              var fields = try JSONSerialization.jsonObject(with: previous) as? [String: Any]
        else { return }
        fields["note"] = note
        fields["color"] = color.rawValue
        let value = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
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
                        throw ReaderFailure.storage(String(localized: "A library record is unreadable."))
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
        try savePayload(JSONEncoder().encode(value), kind: kind, id: id)
    }

    func savePayload(_ payload: Data, kind: ReaderRecordKind, id: String) throws {
        let scope = try ReaderPendingChange(kind: kind, id: id, version: "", payload: payload).scope()
        if let scope, try isClosed(scope) { throw ReaderFailure.missingBook }
        try writePayload(payload, kind: kind, id: id)
        try recordChange(kind, id: id)
    }

    func backupRecords() throws -> [ReaderBackupRecord] {
        try withStatement("SELECT kind, id, payload FROM reader_records WHERE kind != 'bookClosure' ORDER BY kind, id") { statement in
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

    func remove(_ kind: ReaderRecordKind, id: String) throws {
        try writePayload(nil, kind: kind, id: id)
        try recordChange(kind, id: id)
    }

    func pendingChanges(limit: Int) throws -> [ReaderPendingChange] {
        try withStatement("""
            SELECT o.kind, o.id, o.version, r.payload
            FROM reader_outbox o
            LEFT JOIN reader_records r ON o.kind = r.kind AND o.id = r.id
            ORDER BY CASE o.kind WHEN 'bookClosure' THEN 0 WHEN 'pdfRevision' THEN 1 ELSE 2 END, o.rowid LIMIT ?
            """) { statement in
            guard limit > 0, sqlite3_bind_int64(statement, 1, Int64(limit)) == SQLITE_OK else { return [] }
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
            if try isClosed(scope) { return nil }
            if let current = try read(.book, id: scope.bookID, as: ReaderBook.self),
               scope.number != current.generation.number { return nil }
        }
        return try withStatement("""
            SELECT b.system_fields FROM reader_outbox o
            LEFT JOIN reader_cloud_base b ON o.kind = b.kind AND o.id = b.id
            WHERE o.kind = ? AND o.id = ? AND o.version = ?
            """) { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bind(change.version, at: 3, statement)
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return ReaderCloudUpload(systemFields: data(statement, 0))
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
    }

    func acknowledge(_ change: ReaderPendingChange, systemFields: Data) throws {
        try transaction {
            if let scope = try change.scope(), try isClosed(scope) { return }
            if change.kind == .book, let scope = try change.scope(),
               let current = try read(.book, id: scope.bookID, as: ReaderBook.self),
               current.generation != scope { return }
            try writeCloudBase(change, systemFields: systemFields)
            try clearPending(change)
        }
    }

    func stageRemote(_ changes: [ReaderRemoteRecord]) throws {
        try transaction {
            for remote in changes {
                let change = remote.change
                try ReaderCloudMerge.decode(change)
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
        var changed = false
        try applyRemoteBatch(account: account, checkpoint: checkpoint) {
            let remote = try stagedRemote()
            for item in remote where item.change.kind == .bookClosure { try applyRemote(item) }
            for item in remote where item.change.kind != .bookClosure { try applyRemote(item) }
            try execute("DELETE FROM reader_cloud_inbox")
            changed = !remote.isEmpty
        }
        return changed
    }

    func resolveServerConflict(_ remote: ReaderRemoteRecord) throws {
        try ReaderCloudMerge.decode(remote.change)
        try transaction { try applyRemote(remote) }
    }

    func resetCloudCheckpoint(account: String) throws {
        try transaction {
            try withStatement("DELETE FROM reader_cloud_state WHERE account = ?") { statement in
                try bind(account, at: 1, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
            try execute("DELETE FROM reader_cloud_inbox")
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
            try withStatement("""
                INSERT INTO reader_cloud_state (account, checkpoint) VALUES (?, ?)
                ON CONFLICT (account) DO UPDATE SET checkpoint = excluded.checkpoint
                """) { statement in
                try bind(account, at: 1, statement)
                try bind(checkpoint, at: 2, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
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
        try withStatement("""
            INSERT INTO reader_cloud_values (kind, id, payload) VALUES (?, ?, ?)
            ON CONFLICT (kind, id) DO UPDATE SET payload = excluded.payload
            """) { statement in
            try bind(change.kind.rawValue, at: 1, statement)
            try bind(change.id, at: 2, statement)
            try bindOptional(change.payload, at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private func applyRemote(_ remote: ReaderRemoteRecord) throws {
        let change = remote.change
        let kind = change.kind
        let id = change.id
        if kind == .bookClosure {
            guard let payload = change.payload else { return }
            let closure = try JSONDecoder().decode(ReaderBookClosure.self, from: payload)
            try applyBookClosure(closure)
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
        let versionSeen: String? = try withStatement("SELECT version FROM reader_cloud_base WHERE kind = ? AND id = ?") {
            try bind(kind.rawValue, at: 1, $0)
            try bind(id, at: 2, $0)
            switch sqlite3_step($0) {
            case SQLITE_ROW: return text($0, 0)
            case SQLITE_DONE: return nil
            default: throw failure
            }
        }
        guard versionSeen != change.version else { return }
        if let version = try pendingVersion(kind: kind, id: id) {
            let local = ReaderPendingChange(kind: kind, id: id, version: version,
                                            payload: try recordPayload(table: "reader_records", kind: kind, id: id))
            if local.version == change.version {
                try clearPending(local)
            } else {
                let base = try recordPayload(table: "reader_cloud_values", kind: kind, id: id)
                let merged = try ReaderCloudMerge.merge(local: local, remote: change, base: base)
                try writePayload(merged.payload, kind: kind, id: id)
                if ReaderCloudMerge.equivalent(merged.payload, change.payload) {
                    try clearPending(local)
                } else if !ReaderCloudMerge.equivalent(merged.payload, local.payload) {
                    try recordChange(kind, id: id)
                }
                if let conflict = merged.conflict,
                   try recordPayload(table: "reader_records", kind: conflict.kind, id: conflict.id) == nil {
                    try writePayload(conflict.payload, kind: conflict.kind, id: conflict.id)
                    try recordChange(conflict.kind, id: conflict.id)
                }
            }
        } else {
            try writePayload(change.payload, kind: kind, id: id)
        }
        try writeCloudBase(change, systemFields: remote.systemFields)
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
            try withStatement("""
                INSERT INTO reader_records (kind, id, payload) VALUES (?, ?, ?)
                ON CONFLICT (kind, id) DO UPDATE SET payload = excluded.payload
                """) { statement in
                try bind(kind.rawValue, at: 1, statement)
                try bind(id, at: 2, statement)
                try bind(payload, at: 3, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        } else {
            try withStatement("DELETE FROM reader_records WHERE kind = ? AND id = ?") { statement in
                try bind(kind.rawValue, at: 1, statement)
                try bind(id, at: 2, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
        }
    }

    private func recordChange(_ kind: ReaderRecordKind, id: String) throws {
        try withStatement("""
            INSERT INTO reader_outbox (kind, id, version) VALUES (?, ?, ?)
            ON CONFLICT (kind, id) DO UPDATE SET version = excluded.version
            """) { statement in
            try bind(kind.rawValue, at: 1, statement)
            try bind(id, at: 2, statement)
            try bind(UUID().uuidString, at: 3, statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
        }
    }

    private var failure: ReaderFailure {
        .storage(String(cString: sqlite3_errmsg(connection)))
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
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

    func closeDeletedBook(_ generation: ReaderBookGeneration) throws {
        try transaction {
            guard let book = try read(.book, id: generation.bookID, as: ReaderBook.self),
                  book.generation == generation, book.removedAt != nil else { throw ReaderFailure.missingBook }
            let closure = ReaderBookClosure(scope: generation, format: book.format, closedAt: Date())
            try applyBookClosure(closure)
            try save(closure, kind: .bookClosure, id: closure.id)
        }
    }

    func recoveredMarks() throws -> [ReaderRecoveredMark] {
        try withStatement("""
            SELECT book_id, generation, kind, id, payload FROM reader_recovered_marks
            ORDER BY book_id, generation, kind, id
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
                    recovered.append(.init(scope: scope, kind: kind, id: id, payload: payload))
                default: throw failure
                }
            }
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
        for record in try backupRecords() {
            let change = ReaderPendingChange(kind: record.kind, id: record.id, version: "", payload: record.payload)
            guard let item = try change.scope(), item.bookID == scope.bookID, item.number <= scope.number
            else { continue }
            if (record.kind == .pdfMark || record.kind == .textMark),
               try pendingVersion(kind: record.kind, id: record.id) != nil {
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
    }

    private func forgetRecord(kind: ReaderRecordKind, id: String) throws {
        for table in ["reader_records", "reader_outbox", "reader_cloud_base", "reader_cloud_values"] {
            try withStatement("DELETE FROM \(table) WHERE kind = ?1 AND id = ?2") {
                try bind(kind.rawValue, at: 1, $0)
                try bind(id, at: 2, $0)
                guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
            }
        }
    }
}

extension ReaderDatabase {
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
                    UNIQUE (corpus, unit, passage)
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

    func indexSearchUnit(_ unit: Int, passages: [String], in document: ReaderSearchDocument) throws {
        try prepareSearchSchema()
        try transaction {
            try withStatement("INSERT OR IGNORE INTO reader_search_units (corpus, unit) VALUES (?1, ?2)") { statement in
                try bind(document.key, at: 1, statement)
                try bindSearchInteger(unit, at: 2, statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
            guard sqlite3_changes(connection) != 0 else { return }
            try withStatement("""
                INSERT INTO reader_search_passages (corpus, unit, passage, original, normalized)
                VALUES (?1, ?2, ?3, ?4, ?5)
                """) { statement in
                try bind(document.key, at: 1, statement)
                try bindSearchInteger(unit, at: 2, statement)
                for (passage, text) in passages.enumerated() {
                    try Task.checkCancellation()
                    let normalized = ReaderSearchText.normalize(text)
                    guard !normalized.isEmpty else { continue }
                    try bindSearchInteger(passage, at: 3, statement)
                    try bind(Data(text.utf8), at: 4, statement)
                    try bind(normalized, at: 5, statement)
                    guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_reset(statement) == SQLITE_OK
                    else { throw failure }
                }
            }
        }
    }

    func clearSearchIndex(for document: ReaderSearchDocument) throws {
        try prepareSearchSchema()
        try transaction {
            for table in ["reader_search_passages", "reader_search_units"] {
                try withStatement("DELETE FROM \(table) WHERE corpus = ?1") { statement in
                    try bind(document.key, at: 1, statement)
                    guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
                }
            }
        }
    }

    func searchIndexedText(_ query: String, in document: ReaderSearchDocument,
                           unit: Int?, limit: Int) throws -> [ReaderSearchHit] {
        guard !query.isEmpty, limit > 0 else { return [] }
        try prepareSearchSchema()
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
        let scope = unit == nil ? "?2 IS NULL" : "unit = ?2"
        return try withStatement("""
            SELECT unit, passage, original FROM reader_search_passages
            WHERE corpus = ?1 AND \(scope) AND \(candidate)
            ORDER BY unit, passage
            """) { statement in
            try bind(document.key, at: 1, statement)
            if let unit { try bindSearchInteger(unit, at: 2, statement) }
            try bind(longQuery ? ReaderSearchText.quotedFTS(query) : query, at: 3, statement)
            var hits: [ReaderSearchHit] = []
            while hits.count < limit {
                try Task.checkCancellation()
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return hits
                case SQLITE_ROW:
                    guard let original = data(statement, 2), let text = String(data: original, encoding: .utf8)
                    else { throw failure }
                    hits += ReaderSearchText.hits(in: text, normalizedQuery: query,
                                                  unit: Int(sqlite3_column_int64(statement, 0)),
                                                  passage: Int(sqlite3_column_int64(statement, 1)),
                                                  limit: limit - hits.count)
                default: throw failure
                }
            }
            return hits
        }
    }

    private func bindSearchInteger(_ value: Int, at index: Int32, _ statement: OpaquePointer) throws {
        guard sqlite3_bind_int64(statement, index, Int64(value)) == SQLITE_OK else { throw failure }
    }
}
