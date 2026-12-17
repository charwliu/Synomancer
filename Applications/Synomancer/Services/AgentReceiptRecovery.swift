import Foundation
import SQLite3

/// All callers operate inside the transaction that changes their domain checkpoint.
/// The journal contains bindings and decisions, never prompts or book text.
enum AgentLoop {
    enum Tool: String, Sendable {
        case local = "model.local", remote = "model.remote", translation = "translation.start"
        case ask, fetch = "source.fetch", search = "source.search", report, verify
    }

    enum Stage: String {
        case research = "RESEARCH", plan = "PLAN", verify = "VERIFY", translation = "TRANSLATION"

        var allowed: Set<Tool> {
            switch self {
            case .research: [.ask, .fetch]
            case .plan: [.report, .search]
            case .verify: [.verify, .search]
            case .translation: [.translation]
            }
        }
    }

    struct Proposal {
        let tool: Tool
        let arguments: [String: Any]

        init(_ object: [String: Any], stage: Stage) throws {
            guard let name = object["action"] as? String, let tool = Tool(rawValue: name) else {
                throw AgentRunStore.Failure.attemptMismatch
            }
            try AgentLoop.authorize(tool, stage: stage)
            let valid: Bool
            switch tool {
            case .ask: valid = object["question"] is String
            case .fetch: valid = object["quote"] is String || object["quotes"] is [[String: String]]
            case .search: valid = object["query"] is String || object["questions"] is [[String: String]]
            case .report: valid = object["claims"] is [[String: Any]]
            case .verify: valid = object["verdicts"] is [String]
            case .translation, .local, .remote: valid = false // require a user-created action
            }
            guard valid, object.count == 2 else { throw AgentRunStore.Failure.attemptMismatch }
            self.tool = tool
            arguments = object
        }
    }

    static func authorize(_ tool: Tool, stage: Stage) throws {
        guard stage.allowed.contains(tool) else { throw AgentRunStore.Failure.attemptMismatch }
    }

    static func enqueue(_ db: AgentRunDatabase, action: UUID, run: UUID, version: Int,
                        tool: Tool, binding: String) throws {
        try db.write("""
            INSERT INTO agent_actions(id,run,version,tool,binding,state) VALUES(?,?,?,?,?,'pending')
            """, [.text(action.uuidString), .text(run.uuidString), .integer(Int64(version)),
                  .text(tool.rawValue), .text(binding)])
    }

    static func advance(_ db: AgentRunDatabase, action: UUID, from: String, to: String) throws {
        try db.write("UPDATE agent_actions SET state=? WHERE id=? AND state=?",
                     [.text(to), .text(action.uuidString), .text(from)])
        guard try db.read("SELECT changes()", [], map: { $0.integer(0) }).first == 1 else {
            throw AgentRunStore.Failure.attemptMismatch
        }
    }
}

struct AgentAttemptID: Equatable, Sendable {
    let account: String
    let run: UUID
    let action: UUID
    let attempt: UUID
}

/// The execution adapter vets the provider response and binds it to the original attempt.
struct AgentExecutionReceipt: Sendable {
    let id: AgentAttemptID
    var result: Data? = nil
    var finalUsage: Int64? = nil
    /// An opaque provider reference that remains queryable after acknowledgement.
    var resultReference: String? = nil
}

struct AgentReceiptRecovery: Sendable {
    typealias Lookup = @Sendable (AgentAttemptID, String) async throws -> AgentExecutionReceipt?

    let store: AgentRunStore

    func receive(_ receipt: AgentExecutionReceipt) async throws {
        try await store.record(receipt)
        try await store.fillResult(receipt.id)
        try await store.settle(receipt.id)
    }

    func acknowledgeIfRecoverable(_ id: AgentAttemptID, send: @Sendable () async throws -> Void) async throws -> Bool {
        guard try await store.canAcknowledge(id) else { return false }
        try await send()
        return true
    }

    func restore(account: String, lookup: Lookup) async throws {
        for id in try await store.pendingAttempts(account: account) {
            try await store.fillResult(id)
            try await store.settle(id)
            if let reference = try await store.pendingLookup(id),
               let receipt = try await lookup(id, reference) {
                guard receipt.id == id else { throw AgentRunStore.Failure.attemptMismatch }
                try await receive(receipt)
            }
        }
    }
}

actor AgentRunStore {
    enum Failure: Error, Equatable {
        case storage(String), attemptMismatch, runClosed, insufficientBudget, invalidUsage
    }

    struct Snapshot: Equatable, Sendable {
        let phase: String
        let deliveryManifest: String?
        let result: Data?
        let settledUsage: Int64?
        let outstandingReservation: Int64
        let events: [String]
    }

    private struct Attempt {
        let phase: String
        let delivery: String?
        let manifest: String?
        let reserved: Int64
        let usage: Int64?
        let result: Data?
        let pendingResult: Data?
        let pendingUsage: Int64?
        let reference: String?

        var needsResult: Bool { phase == "ACTIVE" && result == nil }
    }

    private let db: AgentRunDatabase

    init(url: URL) throws {
        db = try AgentRunDatabase(url: url)
    }

    func createRun(account: String, run: UUID, budget: Int64) throws {
        guard budget >= 0 else { throw Failure.invalidUsage }
        try db.write(
            "INSERT INTO agent_runs (id, account, budget, phase) VALUES (?, ?, ?, 'ACTIVE')",
            [.text(run.uuidString), .text(account), .integer(budget)])
    }

    /// Registers a previously authorized action before the execution adapter sends it.
    /// A nonnil delivery is the caller's accepted delivery manifest for the final action.
    func register(_ id: AgentAttemptID, reservation: Int64, delivery: String? = nil) throws {
        try db.transaction { try Self.register(in: db, id, reservation: reservation, delivery: delivery) }
    }

    static func register(in db: AgentRunDatabase, _ id: AgentAttemptID, reservation: Int64, delivery: String? = nil) throws {
        guard reservation >= 0 else { throw Failure.invalidUsage }
        let run = try db.read("""
            SELECT phase, budget, (SELECT COALESCE(SUM(COALESCE(usage, reserved)), 0)
                FROM agent_attempts WHERE run = agent_runs.id)
            FROM agent_runs WHERE id = ? AND account = ?
            """, [.text(id.run.uuidString), .text(id.account)]) { row in
            (row.text(0), row.integer(1), row.integer(2))
        }.first
        guard let run, run.0 == "ACTIVE" else { throw Failure.runClosed }
        guard run.1 >= run.2, reservation <= run.1 - run.2 else { throw Failure.insufficientBudget }
        try db.write("""
            INSERT INTO agent_attempts (id, run, action, reserved, final_delivery) VALUES (?, ?, ?, ?, ?)
            """, [.text(id.attempt.uuidString), .text(id.run.uuidString), .text(id.action.uuidString),
                  .integer(reservation), .text(delivery)])
    }

    func record(_ receipt: AgentExecutionReceipt) throws {
        if let usage = receipt.finalUsage, usage < 0 { throw Failure.invalidUsage }
        try db.transaction {
            let attempt = try readAttempt(receipt.id)
            if try !db.read("SELECT 1 FROM agent_events WHERE attempt=? AND kind='projected'",
                            [.text(receipt.id.attempt.uuidString)], map: { $0.integer(0) }).isEmpty { return }
            try db.write("""
                UPDATE agent_attempts SET
                    pending_result = COALESCE(pending_result, ?),
                    pending_usage = COALESCE(pending_usage, ?),
                    provider_reference = COALESCE(provider_reference, ?)
                WHERE id = ?
                """, [.blob(attempt.needsResult ? receipt.result : nil),
                      .integer(attempt.usage == nil ? receipt.finalUsage : nil),
                      .text(attempt.needsResult || attempt.usage == nil ? receipt.resultReference : nil),
                      .text(receipt.id.attempt.uuidString)])
        }
    }

    func canAcknowledge(_ id: AgentAttemptID) throws -> Bool {
        let attempt = try readAttempt(id)
        let resultRecoverable = !attempt.needsResult || attempt.pendingResult != nil || attempt.reference != nil
        let usageRecoverable = attempt.usage != nil || attempt.pendingUsage != nil || attempt.reference != nil
        return resultRecoverable && usageRecoverable
    }

    func fillResult(_ id: AgentAttemptID) throws {
        try db.transaction {
            let attempt = try readAttempt(id)
            guard attempt.needsResult, let result = attempt.pendingResult else { return }
            try db.write("UPDATE agent_attempts SET result = ?, pending_result = NULL WHERE id = ?",
                         [.blob(result), .text(id.attempt.uuidString)])
            try appendEvent("result", id)
            if let delivery = attempt.delivery {
                try db.write("UPDATE agent_runs SET phase = 'DONE', delivery = ? WHERE id = ?",
                             [.text(delivery), .text(id.run.uuidString)])
                try appendEvent("done", id)
            }
        }
    }

    func settle(_ id: AgentAttemptID) throws {
        try db.transaction {
            let attempt = try readAttempt(id)
            guard attempt.usage == nil, let usage = attempt.pendingUsage else { return }
            try db.write("UPDATE agent_attempts SET usage = ?, pending_usage = NULL WHERE id = ?",
                         [.integer(usage), .text(id.attempt.uuidString)])
            try appendEvent("settled", id)
        }
    }

    func pendingAttempts(account: String) throws -> [AgentAttemptID] {
        try db.read("""
            SELECT r.id, a.action, a.id FROM agent_attempts a JOIN agent_runs r ON r.id = a.run
            WHERE r.account = ? AND (a.usage IS NULL OR (r.phase = 'ACTIVE' AND a.result IS NULL))
            AND NOT EXISTS(SELECT 1 FROM agent_events WHERE attempt=a.id AND kind='projected')
            ORDER BY a.rowid
            """, [.text(account)]) { row in
            guard let run = row.text(0).flatMap(UUID.init(uuidString:)),
                  let action = row.text(1).flatMap(UUID.init(uuidString:)),
                  let attempt = row.text(2).flatMap(UUID.init(uuidString:)) else {
                throw Failure.storage("Invalid Agent attempt identity")
            }
            return AgentAttemptID(account: account, run: run, action: action, attempt: attempt)
        }
    }

    func pendingLookup(_ id: AgentAttemptID) throws -> String? {
        let attempt = try readAttempt(id)
        return attempt.needsResult || attempt.usage == nil ? attempt.reference : nil
    }

    func snapshot(_ id: AgentAttemptID) throws -> Snapshot {
        let a = try readAttempt(id)
        let events = try db.read("SELECT kind FROM agent_events WHERE attempt = ? ORDER BY rowid",
                                 [.text(id.attempt.uuidString)]) { $0.text(0) ?? "" }
        return Snapshot(phase: a.phase, deliveryManifest: a.manifest, result: a.result, settledUsage: a.usage,
                        outstandingReservation: a.usage == nil ? a.reserved : 0, events: events)
    }

    private func readAttempt(_ id: AgentAttemptID) throws -> Attempt {
        let result = try db.read("""
            SELECT r.phase, a.final_delivery, r.delivery, a.reserved, a.usage, a.result,
                   a.pending_result, a.pending_usage, a.provider_reference
            FROM agent_attempts a JOIN agent_runs r ON r.id = a.run
            WHERE a.id = ? AND a.action = ? AND a.run = ? AND r.account = ?
            """, [.text(id.attempt.uuidString), .text(id.action.uuidString),
                  .text(id.run.uuidString), .text(id.account)]) { row in
            Attempt(phase: row.text(0) ?? "", delivery: row.text(1), manifest: row.text(2), reserved: row.integer(3),
                    usage: row.optionalInteger(4), result: row.blob(5), pendingResult: row.blob(6),
                    pendingUsage: row.optionalInteger(7), reference: row.text(8))
        }
        guard let attempt = result.first else { throw Failure.attemptMismatch }
        return attempt
    }

    private func appendEvent(_ kind: String, _ id: AgentAttemptID) throws {
        try db.write("INSERT INTO agent_events (attempt, kind) VALUES (?, ?)",
                     [.text(id.attempt.uuidString), .text(kind)])
    }
}

final class AgentRunDatabase {
    enum Value {
        case text(String?), integer(Int64?), blob(Data?)
    }

    struct Row {
        let statement: OpaquePointer

        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
        func optionalInteger(_ column: Int32) -> Int64? {
            sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : integer(column)
        }

        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }

        func blob(_ column: Int32) -> Data? {
            guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: count)
        }
    }

    private let connection: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open Agent database"
            if let handle { sqlite3_close(handle) }
            throw AgentRunStore.Failure.storage(message)
        }
        connection = handle
        sqlite3_busy_timeout(handle, 5_000)
        try execute("""
            PRAGMA foreign_keys = ON;
            PRAGMA synchronous = FULL;
            CREATE TABLE IF NOT EXISTS agent_actions (
                id TEXT PRIMARY KEY, run TEXT NOT NULL, version INTEGER NOT NULL,
                tool TEXT NOT NULL, binding TEXT NOT NULL, state TEXT NOT NULL,
                attempt TEXT UNIQUE, proposal TEXT
            );
            CREATE INDEX IF NOT EXISTS agent_action_run ON agent_actions(run,version);
            CREATE TABLE IF NOT EXISTS agent_runs (
                id TEXT PRIMARY KEY NOT NULL, account TEXT NOT NULL, budget INTEGER NOT NULL,
                phase TEXT NOT NULL, delivery TEXT
            );
            CREATE TABLE IF NOT EXISTS agent_attempts (
                id TEXT PRIMARY KEY NOT NULL, run TEXT NOT NULL REFERENCES agent_runs(id),
                action TEXT NOT NULL UNIQUE, reserved INTEGER NOT NULL, final_delivery TEXT,
                result BLOB, usage INTEGER, pending_result BLOB, pending_usage INTEGER, provider_reference TEXT
            );
            CREATE TABLE IF NOT EXISTS agent_events (
                attempt TEXT NOT NULL REFERENCES agent_attempts(id), kind TEXT NOT NULL, UNIQUE (attempt, kind)
            );
            """)
    }

    deinit { sqlite3_close(connection) }

    func transaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try body()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func write(_ sql: String, _ values: [Value]) throws {
        try statement(sql, values) {
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure }
        }
    }

    func read<T>(_ sql: String, _ values: [Value], map: (Row) throws -> T) throws -> [T] {
        try statement(sql, values) { statement in
            var rows: [T] = []
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                rows.append(try map(Row(statement: statement)))
                step = sqlite3_step(statement)
            }
            guard step == SQLITE_DONE else { throw failure }
            return rows
        }
    }

    private func statement<T>(_ sql: String, _ values: [Value], _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &handle, nil) == SQLITE_OK, let handle else { throw failure }
        defer { sqlite3_finalize(handle) }
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let code: Int32
            switch value {
            case .text(let text?): code = sqlite3_bind_text(handle, position, text, -1, transient)
            case .integer(let number?): code = sqlite3_bind_int64(handle, position, number)
            case .blob(let data?) where data.isEmpty: code = sqlite3_bind_zeroblob(handle, position, 0)
            case .blob(let data?):
                code = data.withUnsafeBytes {
                    sqlite3_bind_blob64(handle, position, $0.baseAddress, UInt64($0.count), transient)
                }
            default: code = sqlite3_bind_null(handle, position)
            }
            guard code == SQLITE_OK else { throw failure }
        }
        return try body(handle)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private var failure: AgentRunStore.Failure {
        .storage(String(cString: sqlite3_errmsg(connection)))
    }
}
