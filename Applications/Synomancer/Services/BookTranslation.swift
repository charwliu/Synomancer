import CoreGraphics
import Foundation
import CryptoKit

struct TranslationFailure: LocalizedError {
    var errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

struct BookTranslation: Codable, Identifiable, Sendable {
    enum Phase: String, Codable { case paused = "已暂停", running = "翻译中", cancelled = "已取消", draft = "未校对稿" }
    struct Configuration: Codable, Equatable, Sendable {
        let book: String
        let generation: Int
        let revision: String
        let model: String
        let glossary: String
        var target = "zh-Hans"
        var template = "local-draft-v1"
        var extraction: UUID?
        var spacious: Bool?
        var plan: Plan?
        var fork: Fork?
    }

    struct Plan: Codable, Equatable, Sendable {
        let folder: String?
        let pdf: Bool
        let proofService: String?
        let endpoint: URL?
        let wholeBook: Bool
    }

    struct Fork: Codable, Equatable, Sendable {
        let parent: UUID
        let count: Int
        let digest: Data
    }

    struct RevisionPlan: Sendable {
        let fork: Fork
        let reuse: [Int: String]
        let affected: [Int]
        let protected: Set<Int>
    }

    struct Milestone: Codable, Sendable, Equatable {
        let message: String
        var manuscript: String?
        var project: String?
        var pdf: String?
        var draftDigest: Data?
        var path: String?
    }

    // Persist structure independently of editable text. No TeX source or paths
    // are accepted from the book, a model, or an incoming transfer.
    indirect enum Formula: Codable, Sendable {
        case atom(String)
        case group([Formula])
        case fraction(Formula, Formula, Bool)
        case radical(Formula, Formula?)
        case overline(Formula)
        case script(Formula, Formula?, Formula?)
        case limits(Formula, Formula?, Formula?)
        case matrix([[Formula]])
        case space
    }

    struct Structure: Codable, Sendable {
        enum Kind: String, Codable, Sendable {
            case paragraph, heading, listItem, caption, note, tableCell, figure, equation
        }
        let kind: Kind
        let offset: Int
        var label: String = ""
        var formula: Formula?
        var png: Data?
        var originalHash: String?
        struct Cell: Codable, Sendable {
            let position: Int
            let columns: Int
            let count: Int

            // Legacy tables have only a linear position and a column count.
            struct Placement: Codable, Sendable {
                let row: Int
                let column: Int
                let rowSpan: Int
                let columnSpan: Int
                let header: Bool
                let rows: Int
                let headerRows: Int

                var description: String {
                    let kind = header ? "表头" : "表格"
                    let span = rowSpan > 1 || columnSpan > 1 ? " · 占 \(rowSpan) 行 \(columnSpan) 列" : ""
                    return "\(kind) · 第 \(row + 1) 行第 \(column + 1) 列" + span
                }
            }
            var placement: Placement?
        }
        struct Reference: Codable, Sendable {
            let target: Int
            let footnote: Bool
        }
        var references: [Reference]?
        // Unrotated PDF user space, clipped to the visible crop box.
        var pdfRegion: CGRect?
        var cell: Cell?
        var paragraph: Int?
        // Discontinuous EPUB paragraphs navigate to their first physical fragment.
        var anchorLength: Int?
        var inline = false
        var warning: String?
        var fixed: Bool { kind == .figure || kind == .equation }
    }

    static let maxOutputTokens = 16_384
    // Separate storage bound for UTF-8 output, including multi-character tokens.
    static let maxTranslationBytes = 96 * 1024

    struct Block: Codable, Sendable, Identifiable {
        let id: Int
        let unit: Int
        let source: String
        var translation: String?
        var issue: String?

        var structure: Structure?

        var fixed: Bool { structure?.fixed == true }
        var originalText: String {
            guard let structure, structure.fixed else { return source }
            let kind = structure.kind == .figure ? "插图" : "公式"
            return "【" + kind + "】" + structure.label
        }
        var draftText: String {
            if fixed { return issue ?? "按底本排版" }
            return translation ?? "【缺少正文】"
        }

        var digest: String {
            var data = Data(source.utf8)
            if var structure {
                // PNG encoders can differ across systems. Bind to the original resource.
                structure.png = nil
                // Ignore sub-pixel floating point noise between PDFKit versions.
                if let region = structure.pdfRegion {
                    func snap(_ n: CGFloat) -> CGFloat { (n * 16).rounded() / 16 }
                    structure.pdfRegion = CGRect(x: snap(region.minX), y: snap(region.minY),
                                                 width: snap(region.width), height: snap(region.height))
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                data.append(0)
                if let layout = try? encoder.encode(structure) { data.append(layout) }
            }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        static func split(_ units: [[String]]) throws -> [Self] {
            var result = [Self]()
            for (unit, paragraphs) in units.enumerated() {
                try Task.checkCancellation()
                let before = result.count
                for paragraph in paragraphs {
                    var rest = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)[...]
                    while !rest.isEmpty {
                        var chunk = rest.prefix(700)
                        if chunk.count < rest.count, let end = chunk.lastIndex(where: { ".!?。！？； ".contains($0) }),
                           chunk.distance(from: chunk.startIndex, to: end) > 350 { chunk = chunk[...end] }
                        rest = rest.dropFirst(chunk.count)
                        if !chunk.allSatisfy(\.isWhitespace) {
                            result.append(Self(id: result.count, unit: unit, source: String(chunk)))
                        }
                    }
                }
                if before == result.count {
                    result.append(Self(id: result.count, unit: unit, source: "", issue: "未能提取正文，请检查原页或章节。"))
                }
            }
            guard result.contains(where: { !$0.source.isEmpty }) else { throw TranslationFailure("全书没有可翻译的文本。") }
            return result
        }

        func accepting(_ translation: String, truncated: Bool) throws -> Self {
            guard !truncated else { throw TranslationFailure("第 \(id + 1) 段译文被截断，请重试。") }
            guard translation.utf8.count <= BookTranslation.maxTranslationBytes else { throw TranslationFailure("第 \(id + 1) 段译文过长，请重试。") }
            guard !translation.allSatisfy(\.isWhitespace) else { throw TranslationFailure("第 \(id + 1) 段译文为空，请重试。") }
            var block = self
            block.translation = translation
            func numbers(_ text: String) -> [String] {
                text.matches(of: /[0-9]+(?:[.,][0-9]+)*/).map { String($0.output) }.sorted()
            }
            if numbers(source) != numbers(translation) { block.issue = [structure?.warning, "数字变化，需对照原文。"].compactMap { $0 }.joined(separator: " · ") }
            return block
        }
    }

    struct Catalog: Sendable {
        let units: Int
        var entries = 0
        var unresolved = [String]()
        struct Start: Comparable, Sendable {
            let unit: Int
            let offset: Int

            static func < (lhs: Self, rhs: Self) -> Bool {
                (lhs.unit, lhs.offset) < (rhs.unit, rhs.offset)
            }
        }
        var starts = [Start]()

        // Resolve against the saved source offsets so interrupted drafts keep their original IDs.
        func chapter(of block: Block) -> Int {
            guard !starts.isEmpty else { return block.unit }
            let position = Start(unit: block.unit, offset: block.structure?.offset ?? 0)
            var lower = 0, upper = starts.count
            while lower < upper {
                let mid = lower + (upper - lower) / 2
                if position < starts[mid] { upper = mid } else { lower = mid + 1 }
            }
            return lower
        }
    }

    let id: UUID
    let config: Configuration
    let title: String
    let total: Int
    var completed = 0
    var issues = 0
    var revision = 0
    var phase = Phase.paused
    var owner: UUID?
    var execution: UUID?
    var reason: String?
    var origin: TranslationTransfer.Origin?
    var deliveredPDF: String?
    // Older tasks have no independent extraction checksum.
    var sourceHash: String?
}

actor BookTranslationStore {
    typealias Job = BookTranslation
    typealias Value = AgentRunDatabase.Value
    private let db: AgentRunDatabase
    private static let process = UUID()
    private let process: UUID
    private let stale = TranslationFailure("译书任务已变化，请刷新。")

    init(url: URL, process: UUID? = nil) throws {
        self.process = process ?? Self.process
        db = try AgentRunDatabase(url: url)
        try TranslationWorkspace.setup(db)
        try db.write("CREATE TABLE IF NOT EXISTS translations(id TEXT PRIMARY KEY, config TEXT UNIQUE NOT NULL, job BLOB NOT NULL)", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_blocks(job TEXT, n INTEGER, block BLOB NOT NULL, PRIMARY KEY(job,n))", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_starts(action TEXT PRIMARY KEY, job TEXT, subscriber TEXT)", [])
        try db.write("""
            CREATE TABLE IF NOT EXISTS translation_chats(
                conversation TEXT NOT NULL, job TEXT NOT NULL, action TEXT NOT NULL UNIQUE,
                PRIMARY KEY(conversation,job), FOREIGN KEY(action) REFERENCES translation_starts(action))
            """, [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_outputs(job TEXT, n INTEGER, hash BLOB, protected INTEGER, PRIMARY KEY(job,n))", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_access(job TEXT PRIMARY KEY, bookmark BLOB)", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_steps(seq INTEGER PRIMARY KEY, job TEXT, data BLOB)", [])
        try db.write("CREATE INDEX IF NOT EXISTS steps_by_job ON translation_steps(job,seq)", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_detached(subscriber TEXT PRIMARY KEY)", [])
        try db.write("CREATE TABLE IF NOT EXISTS translation_events(job TEXT, seq INTEGER, snapshot BLOB, PRIMARY KEY(job,seq))", [])
    }

    private func key(_ id: UUID) -> Value { .text(id.uuidString) }

    private func load(_ id: UUID) throws -> Job {
        guard let job = try db.read("SELECT job FROM translations WHERE id=?", [key(id)], map: {
            try JSONDecoder().decode(Job.self, from: $0.blob(0) ?? Data())
        }).first, job.id == id else { throw stale }
        return job
    }

    private func record(_ job: Job) throws {
        let data = try JSONEncoder().encode(job)
        try db.write("UPDATE translations SET job=? WHERE id=?", [.blob(data), key(job.id)])
        try db.write("INSERT INTO translation_events VALUES(?,?,?)", [key(job.id), .integer(Int64(job.revision)), .blob(data)])
    }

    private func verifyExtraction(_ job: Job, blocks: [Job.Block]) throws {
        // OCR and extraction can change without a new file revision.
        let existing = try allBlocks(job)
        guard existing.count == blocks.count, zip(existing, blocks).allSatisfy({ saved, proposed in
            saved.id == proposed.id && saved.unit == proposed.unit &&
            saved.digest == proposed.digest
        }) else { throw TranslationFailure("本次取文与已有任务不同，请核对识别设置和底本。") }
    }

    func milestone(_ id: UUID, _ value: Job.Milestone) throws {
        try db.transaction {
            guard try load(id).phase == .draft else { throw stale }
            if try steps(id, after: 0, latest: true).first?.1 != value {
                try db.write("INSERT INTO translation_steps(job,data) VALUES(?,?)", [key(id), .blob(try JSONEncoder().encode(value))])
            }
        }
    }

    func steps(_ id: UUID, after: Int, latest: Bool = false) throws -> [(Int, Job.Milestone)] {
        let order = latest ? "DESC LIMIT 1" : "ASC LIMIT 100"
        return try db.read("SELECT seq,data FROM translation_steps WHERE job=? AND seq>? ORDER BY seq " + order,
                           [key(id), .integer(Int64(after))]) {
            (Int($0.integer(0)), try JSONDecoder().decode(Job.Milestone.self, from: $0.blob(1) ?? Data()))
        }
    }

    func access(_ id: UUID) throws -> Data? {
        try db.read("SELECT bookmark FROM translation_access WHERE job=?", [key(id)]) { $0.blob(0) }.first ?? nil
    }

    func revisionPlan(parent id: UUID, count: Int, terms: String, blocks: [Job.Block],
                      edits: [Int: String]) throws -> Job.RevisionPlan {
        let parent = try load(id)
        guard count >= 0, count <= parent.completed, parent.config.glossary != terms else { throw stale }
        try verifyExtraction(parent, blocks: blocks)
        let old = try translatedRows(parent, from: 0)
        let changed = Set(parent.config.glossary.components(separatedBy: .newlines))
            .symmetricDifference(terms.components(separatedBy: .newlines))
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let keys = changed.map { $0.components(separatedBy: "=")[0].trimmingCharacters(in: .whitespaces) }
        let global = changed.contains { !$0.contains("=") } || keys.contains("")
        let affected = blocks.filter { block in
            !block.source.isEmpty && (global || keys.contains { block.source.localizedStandardContains($0) })
        }.map(\.id)
        let hits = Set(affected)
        let outputs = try db.read("SELECT n,hash,protected FROM translation_outputs WHERE job=?", [key(id)]) {
            (Int($0.integer(0)), ($0.blob(1) ?? Data(), $0.integer(2) != 0))
        }
        var hashes = Dictionary(uniqueKeysWithValues: outputs)
        // Jobs migrated before per-block hashes were introduced still have their original database snapshot.
        if hashes.count < count {
            let archived = try db.read("SELECT block FROM translation_backup WHERE job=? AND n<?", [key(id), .integer(Int64(count))]) {
                try JSONDecoder().decode(Job.Block.self, from: $0.blob(0) ?? Data())
            }
            for row in archived where hashes[row.id] == nil {
                if let text = row.translation { hashes[row.id] = (TranslationWorkspace.digest(Data(text.utf8)), false) }
            }
        }
        var protected = Set<Int>(), reuse = [Int: String]()
        for row in old.prefix(count) {
            guard let text = edits[row.id] ?? row.translation else { continue }
            if edits[row.id] != nil || hashes[row.id].map({ $0.1 || $0.0 != TranslationWorkspace.digest(Data(text.utf8)) }) == true {
                protected.insert(row.id)
            }
            if !hits.contains(row.id) || protected.contains(row.id) { reuse[row.id] = text }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(reuse)
        bytes.append(try encoder.encode(protected.sorted()))
        let fork = Job.Fork(parent: id, count: count, digest: TranslationWorkspace.digest(bytes))
        return .init(fork: fork, reuse: reuse, affected: affected, protected: protected)
    }

    func workspace() throws -> URL? { try TranslationWorkspace.root(db) }

    func migrate(to folder: URL, bookmark: Data?, catalogs: [UUID: Job.Catalog],
                 copyExisting: (@Sendable (URL, URL) throws -> Void)? = nil) throws -> Int {
        try Self.migrate(in: db, to: folder, bookmark: bookmark, catalogs: catalogs, copyExisting: copyExisting) {}
    }

    static func migrate(in db: AgentRunDatabase, to folder: URL, bookmark: Data?, catalogs: [UUID: Job.Catalog],
                        copyExisting: ((URL, URL) throws -> Void)?, finalize: () throws -> Void) throws -> Int {
        var count = 0
        try db.transaction {
            if let path = try db.read("SELECT path FROM translation_root WHERE id=1", [], map: { $0.text(0) ?? "" }).first {
                // A stale bookmark may no longer resolve. Explicitly picking the
                // same directory restores access without re-running migration.
                let resolved = try? TranslationWorkspace.root(db)
                if path != folder.path && resolved?.standardizedFileURL.path != folder.standardizedFileURL.path {
                    guard let previous = resolved, let copyExisting else {
                        throw TranslationFailure("翻译工作目录暂不可访问，请恢复原目录的授权后重试。")
                    }
                    let jobs = try db.read("SELECT job FROM translations", []) {
                        try JSONDecoder().decode(Job.self, from: $0.blob(0) ?? Data())
                    }
                    guard !jobs.contains(where: { $0.phase == .running }) else {
                        throw TranslationFailure("请先暂停正在运行的翻译任务。")
                    }
                    let access = previous.startAccessingSecurityScopedResource()
                    defer { if access { previous.stopAccessingSecurityScopedResource() } }
                    let names = try db.read("SELECT folder FROM translation_books", []) { $0.text(0) ?? "" }
                    for name in names {
                        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                            throw TranslationWorkspace.conflict
                        }
                        try copyExisting(TranslationWorkspace.file(previous, name), TranslationWorkspace.file(folder, name))
                    }
                }
                try db.write("UPDATE translation_root SET path=?,bookmark=? WHERE id=1", [.text(folder.path), .blob(bookmark)])
                try finalize()
                return
            }
            let jobs = try db.read("SELECT job FROM translations ORDER BY rowid", []) {
                try JSONDecoder().decode(Job.self, from: $0.blob(0) ?? Data())
            }
            guard !jobs.contains(where: { $0.phase == .running }) else { throw TranslationFailure("请先暂停正在运行的翻译任务。") }
            try db.write("INSERT INTO translation_root VALUES(1,?,?)", [.text(folder.path), .blob(bookmark)])
            for job in jobs {
                try Task.checkCancellation()
                let rows = try db.read("SELECT block FROM translation_blocks WHERE job=? ORDER BY n", [.text(job.id.uuidString)]) {
                    try JSONDecoder().decode(Job.Block.self, from: $0.blob(0) ?? Data())
                }
                guard rows.count == job.total, rows.enumerated().allSatisfy({ $0.offset == $0.element.id }) else {
                    throw TranslationWorkspace.conflict
                }
                try TranslationWorkspace(db: db, job: job).create(root: folder, rows: rows, catalog: catalogs[job.id], archive: true)
                count += 1
            }
            try finalize()
        }
        return count
    }

    #if os(macOS)
    func reextract(_ snapshot: Job, blocks: [Job.Block], catalog: Job.Catalog, template: String, action: UUID) throws -> String {
        let job = try load(snapshot.id)
        guard job.revision == snapshot.revision, job.phase != .running, job.config == snapshot.config,
              !blocks.isEmpty, blocks.enumerated().allSatisfy({ $0.offset == $0.element.id && $0.element.translation == nil }),
              try workspace() != nil else { throw stale }
        let hash = try TranslationTransfer.hash(blocks)
        let files = TranslationWorkspace(db: db, job: job)
        let expected = try job.sourceHash ?? files.access { directory, _ in
            let data = try Data(contentsOf: TranslationWorkspace.file(directory, "book.json"))
            return try JSONDecoder().decode(TranslationWorkspace.Index.self, from: data).sourceHash
        }
        if hash != expected {
            var config = job.config
            config.template = template
            config.extraction = action
            config.fork = nil
            config.plan = nil
            let fresh = try start(config: config, title: job.title, blocks: blocks, action: action, catalog: catalog)
            return "段落或结构变化，已保留旧任务并新建暂停任务（" + String(fresh.total) + " 段）。请在本机任务中查看。"
        }
        var result = ""
        try db.transaction {
            let current = try load(job.id)
            guard current.revision == job.revision, current.phase != .running else { throw stale }
            result = try files.rebuildOriginal(blocks)
        }
        return result + " 译稿、校对稿和翻译进度已保留。"
    }
    #endif

    func start(config: Job.Configuration, title: String, blocks: [Job.Block], action: UUID,
               subscriber: UUID? = nil, conversation: UUID? = nil, catalog: Job.Catalog? = nil, bookmark: Data? = nil) throws -> Job {
        guard (config.plan?.folder != nil) == (bookmark != nil),
              config.plan?.pdf != true || bookmark != nil else { throw stale }
        // Persistent chat actions use their own unique ID as the subscription token.
        guard conversation == nil || subscriber == action else { throw stale }
        guard config.target == "zh-Hans", ["local-draft-v1", "structured-v2", "linked-v3", "pdf-layout-v1", "tables-v4", "epub-v5"].contains(config.template) else { throw stale }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let configKey = Value.text(try encoder.encode(config).base64EncodedString())
        var result: Job?
        try db.transaction {
            if let subscriber, try detached(subscriber) { throw stale }
            if let previous = try db.read("SELECT job,subscriber FROM translation_starts WHERE action=?", [key(action)], map: {
                ($0.text(0), $0.text(1))
            }).first {
                guard let id = UUID(uuidString: previous.0 ?? ""), previous.1 == subscriber?.uuidString else { throw stale }
                let job = try load(id)
                let owner = try db.read("SELECT conversation FROM translation_chats WHERE action=?", [key(action)]) {
                    $0.text(0) ?? ""
                }.first
                guard job.config == config, owner == conversation?.uuidString else { throw stale }
                try verifyExtraction(job, blocks: blocks)
                try Task.checkCancellation()
                result = job
                return
            }
            let job: Job
            if let id = try db.read("SELECT id FROM translations WHERE config=?", [configKey], map: { $0.text(0) ?? "" }).first {
                guard let uuid = UUID(uuidString: id) else { throw stale }
                job = try load(uuid)
                try verifyExtraction(job, blocks: blocks)
            } else {
                guard !blocks.isEmpty, blocks.enumerated().allSatisfy({ $0.offset == $0.element.id && $0.element.translation == nil }),
                      !config.model.isEmpty, config.glossary.utf8.count <= 4096 else { throw stale }
                job = Job(id: UUID(), config: config, title: title, total: blocks.count,
                          sourceHash: try TranslationTransfer.hash(blocks))
                try db.write("INSERT INTO translations VALUES(?,?,?)", [key(job.id), configKey, .blob(try encoder.encode(job))])
                try record(job)
                if let root = try workspace() {
                    try TranslationWorkspace(db: db, job: job).create(root: root, rows: blocks, catalog: catalog, archive: false)
                } else {
                    for block in blocks {
                        try db.write("INSERT INTO translation_blocks VALUES(?,?,?)",
                                     [key(job.id), .integer(Int64(block.id)), .blob(try encoder.encode(block))])
                    }
                }
            }
            if let bookmark {
                try db.write("INSERT OR REPLACE INTO translation_access VALUES(?,?)", [key(job.id), .blob(bookmark)])
            }
            try AgentLoop.authorize(.translation, stage: .translation)
            try AgentLoop.enqueue(db, action: action, run: job.id, version: job.revision,
                                  tool: .translation, binding: SHA256.hash(data: try encoder.encode(config)).map { String(format: "%02x", $0) }.joined())
            try AgentLoop.advance(db, action: action, from: "pending", to: "attached")
            try db.write("INSERT INTO translation_starts VALUES(?,?,?)", [key(action), key(job.id), .text(subscriber?.uuidString)])
            if let conversation {
                if let previous = try db.read("SELECT action FROM translation_chats WHERE conversation=? AND job=?",
                                              [key(conversation), key(job.id)], map: { $0.text(0) ?? "" }).first,
                   let old = UUID(uuidString: previous) {
                    try detach(old)
                }
                try db.write("INSERT OR REPLACE INTO translation_chats VALUES(?,?,?)",
                             [key(conversation), key(job.id), key(action)])
            }
            try Task.checkCancellation()
            result = job
        }
        guard let result else { throw stale }
        return result
    }

    private func detached(_ subscriber: UUID) throws -> Bool {
        try !db.read("SELECT 1 FROM translation_detached WHERE subscriber=?", [key(subscriber)]) { _ in true }.isEmpty
    }

    func detach(_ subscriber: UUID) throws {
        try db.write("INSERT OR IGNORE INTO translation_detached VALUES(?)", [key(subscriber)])
    }

    func events(_ id: UUID, subscriber: UUID, after: Int) throws -> [Job] {
        guard try !detached(subscriber),
              try !db.read("SELECT 1 FROM translation_starts WHERE job=? AND subscriber=?", [key(id), key(subscriber)], map: { _ in true }).isEmpty
        else { return [] }
        return try db.read("SELECT snapshot FROM translation_events WHERE job=? AND seq>? ORDER BY seq",
                           [key(id), .integer(Int64(after))]) { try JSONDecoder().decode(Job.self, from: $0.blob(0) ?? Data()) }
    }

    struct ChatLink: Identifiable, Sendable {
        let id: UUID
        let job: Job
    }

    func chatLinks(_ conversation: UUID) throws -> [ChatLink] {
        let links = try db.read("""
            SELECT c.action, e.snapshot FROM translation_chats c
            JOIN translation_events e ON e.job=c.job AND e.seq=(
                SELECT MAX(seq) FROM translation_events WHERE job=c.job)
            WHERE c.conversation=? AND NOT EXISTS (
                SELECT 1 FROM translation_detached d WHERE d.subscriber=c.action)
            ORDER BY c.rowid DESC
            """, [key(conversation)]) { row -> ChatLink in
            guard let action = UUID(uuidString: row.text(0) ?? "") else { throw stale }
            return ChatLink(id: action, job: try JSONDecoder().decode(Job.self, from: row.blob(1) ?? Data()))
        }
        return try links.map { ChatLink(id: $0.id, job: try recover($0.job)) }
    }

    private func recover(_ job: Job) throws -> Job {
        guard job.phase == .running, job.owner != process else { return job }
        do { return try stop(job, reason: "上次执行中断，请继续。") }
        catch is TranslationFailure { return try load(job.id) }
    }

    func history() throws -> [Job] {
        let jobs = try db.read("SELECT job FROM translations ORDER BY rowid DESC", []) {
            try JSONDecoder().decode(Job.self, from: $0.blob(0) ?? Data())
        }
        return try jobs.map(recover)
    }

    private func change(_ snapshot: Job, stopping: Bool = false, _ operation: (inout Job) throws -> Void) throws -> Job {
        var job = snapshot
        try db.transaction {
            job = try load(snapshot.id)
            // A progress update may race a stop button. Never stop a newer execution.
            guard job.execution == snapshot.execution,
                  job.revision == snapshot.revision || (stopping && snapshot.execution != nil) else { throw stale }
            try operation(&job)
            job.revision += 1
            try record(job)
        }
        if job.completed > snapshot.completed { try TranslationWorkspace(db: db, job: job).flush() }
        return job
    }

    func begin(_ snapshot: Job) throws -> Job {
        try change(snapshot) { job in
            guard job.phase == .paused || job.phase == .cancelled else { throw stale }
            job.phase = .running
            job.execution = UUID()
            job.owner = process
            job.reason = nil
        }
    }

    func stop(_ snapshot: Job, cancel: Bool = false, reason: String? = nil) throws -> Job {
        try change(snapshot, stopping: true) { job in
            guard job.phase == .running || (cancel && job.phase == .paused) else { throw stale }
            job.phase = cancel ? .cancelled : .paused
            job.execution = nil
            job.owner = nil
            job.reason = reason
        }
    }

    private func block(_ job: Job, index: Int) throws -> Job.Block {
        guard let block = try TranslationWorkspace(db: db, job: job).read(index..<(index + 1)).first else { throw stale }
        return block
    }

    func next(_ snapshot: Job) throws -> Job.Block {
        let job = try load(snapshot.id)
        guard job.phase == .running, job.owner == process, job.revision == snapshot.revision,
              job.execution == snapshot.execution else { throw stale }
        return try block(job, index: job.completed)
    }

    func nextChapter(_ snapshot: Job, catalog: Job.Catalog) throws -> [Job.Block] {
        let first = try next(snapshot)
        let chapter = catalog.chapter(of: first)
        var rows = [first]
        var bytes = first.source.utf8.count
        // Bound work for exceptionally long chapters, indexes and books with incomplete TOCs.
        let end = min(snapshot.total, first.id + 256)
        for row in try TranslationWorkspace(db: db, job: snapshot).read((first.id + 1)..<end) {
            try Task.checkCancellation()
            guard catalog.chapter(of: row) == chapter else { break }
            bytes += row.source.utf8.count
            if bytes > 40_000 { break }
            rows.append(row)
        }
        return rows
    }

    func commit(_ snapshot: Job, blockID: Int, output: String, truncated: Bool) throws -> Job {
        try commitRange(snapshot, firstID: blockID, outputs: [output], singleTruncated: truncated)
    }

    func commitChapter(_ snapshot: Job, rows: [Job.Block], outputs: [String], protected: Set<Int> = []) throws -> Job {
        guard let first = rows.first, rows.count == outputs.count,
              rows.enumerated().allSatisfy({ $0.element.id == snapshot.completed + $0.offset }) else { throw stale }
        return try commitRange(snapshot, firstID: first.id, outputs: outputs, singleTruncated: nil, protected: protected)
    }

    private func commitRange(_ snapshot: Job, firstID: Int, outputs: [String], singleTruncated: Bool?, protected: Set<Int> = []) throws -> Job {
        try change(snapshot) { job in
            guard job.phase == .running, job.owner == process, firstID == job.completed,
                  !outputs.isEmpty, outputs.count <= job.total - job.completed else { throw stale }
            let workspace = TranslationWorkspace(db: db, job: job)
            let sources = try workspace.read(firstID..<(firstID + outputs.count))
            var results = [Job.Block]()
            for (source, output) in zip(sources, outputs) {
                try Task.checkCancellation()
                guard singleTruncated != nil || !source.source.isEmpty || output.isEmpty else { throw stale }
                let result = source.source.isEmpty ? source : try source.accepting(output, truncated: singleTruncated ?? false)
                if let text = result.translation {
                    try db.write("INSERT OR REPLACE INTO translation_outputs VALUES(?,?,?,?)", [
                        key(job.id), .integer(Int64(result.id)), .blob(TranslationWorkspace.digest(Data(text.utf8))),
                        .integer(protected.contains(result.id) ? 1 : 0)])
                }
                results.append(result)
                job.completed += 1
                if result.issue != nil { job.issues += 1 }
            }
            try workspace.append(results)
            if job.completed == job.total { job.phase = .draft; job.owner = nil; job.execution = nil }
        }
    }

    // Read only the committed prefix. A newer revision may have arrived since the UI's last poll.
    func translatedRows(_ snapshot: Job, from start: Int) throws -> [Job.Block] {
        let job = try load(snapshot.id)
        guard job.config == snapshot.config, start >= 0, start <= snapshot.completed,
              snapshot.completed <= job.completed else { throw stale }
        let rows = try TranslationWorkspace(db: db, job: job).read(start..<snapshot.completed)
        guard rows.count == snapshot.completed - start, rows.enumerated().allSatisfy({
            $0.element.id == start + $0.offset && ($0.element.source.isEmpty || $0.element.translation != nil)
        }) else { throw stale }
        return rows
    }

    func draft(_ snapshot: Job) throws -> [Job.Block] {
        let job = try load(snapshot.id)
        guard job.phase == .draft, job.revision == snapshot.revision else { throw stale }
        let rows = try TranslationWorkspace(db: db, job: job).read(0..<job.total)
        guard rows.count == job.total, rows.enumerated().allSatisfy({ $0.offset == $0.element.id &&
            ($0.element.fixed || $0.element.translation != nil || $0.element.issue != nil) }) else { throw stale }
        return rows
    }
}

/// Only content and provenance cross devices. Execution IDs, scopes, file paths
/// and permissions stay in their respective databases.
struct TranslationTransfer: Codable, Sendable {
    struct Origin: Codable, Sendable, Equatable {
        let job: UUID
        let model: String
    }
    static let receiver = "KernStride · Mac 离线接力"
    static let limit = 32 * 1024 * 1024
    static let mismatch = TranslationFailure("接力文件与底本、术语表或已有译段不符，或没有更新的进度。")

    let version: Int
    let book: String
    let revision: String
    let glossary: String
    let sourceHash: String
    let total: Int
    let origin: Origin?
    let translations: [String?]
    var deliveredPDF: String?

    static func draftDigest(_ values: [String?]) throws -> Data {
        TranslationWorkspace.digest(try JSONEncoder().encode(values))
    }

    @concurrent static func checkPDF(_ url: URL, digest: String) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var size = 0
        while let part = try file.read(upToCount: 1024 * 1024), !part.isEmpty {
            try Task.checkCancellation()
            guard size > 0 || part.starts(with: Data("%PDF-".utf8)) else { throw mismatch }
            size += part.count
            guard size <= 64 * 1024 * 1024 else { throw mismatch }
            hash.update(data: part)
        }
        guard size > 0, hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw TranslationFailure("所选 PDF 与接力文件中的交付摘要不符。")
        }
    }

    static func hash(_ rows: [BookTranslation.Block]) throws -> String {
        var hash = SHA256()
        for row in rows {
            try Task.checkCancellation()
            hash.update(data: Data("\(row.id) \(row.unit) \(row.digest)\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func verify(_ config: BookTranslation.Configuration, rows: [BookTranslation.Block]) throws {
        guard version == 1, book == config.book, revision == config.revision,
              glossary.utf8.elementsEqual(config.glossary.utf8), total == rows.count,
              sourceHash == (try Self.hash(rows)) else { throw Self.mismatch }
    }

    @concurrent static func read(_ url: URL) async throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL else { throw Self.mismatch }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else { throw Self.mismatch }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= limit,
              let data = try file.read(upToCount: limit + 1), data.count == info.st_size,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.version == 1, value.glossary.utf8.count <= 4096, value.total > 0,
              value.translations.count <= value.total, (value.origin == nil) == value.translations.isEmpty,
              (value.origin?.model.utf8.count ?? 1) <= 512 else { throw mismatch }
        return value
    }

    @concurrent func write(to folder: URL) async throws -> URL {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.limit else { throw TranslationFailure("接力文件超过 32 MiB。") }
        let kind = origin == nil ? "Request" : "Draft"
        let url = folder.appending(path: "Translation-\(kind)-\(UUID()).json")
        try Task.checkCancellation()
        try data.write(to: url, options: .withoutOverwriting)
        return url
    }
}

extension BookTranslationStore {
    private func allBlocks(_ job: Job) throws -> [Job.Block] {
        let rows = try TranslationWorkspace(db: db, job: job).read(0..<job.total)
        guard rows.count == job.total, rows.enumerated().allSatisfy({ $0.offset == $0.element.id }) else { throw stale }
        return rows
    }

    func transfer(_ snapshot: Job) throws -> TranslationTransfer {
        let job = try load(snapshot.id)
        let request = job.config.model == TranslationTransfer.receiver
        guard job.phase != .cancelled, job.config == snapshot.config,
              request || job.completed > 0 else { throw stale }
        let rows = try allBlocks(job)
        let texts = request ? [] : rows.prefix(job.completed).map(\.translation)
        var pdf: String?
        if !request, job.phase == .draft, let step = try steps(job.id, after: 0, latest: true).first?.1,
           step.draftDigest == (try TranslationTransfer.draftDigest(texts)) {
            pdf = step.pdf
        }
        return try TranslationTransfer(version: 1, book: job.config.book, revision: job.config.revision,
            glossary: job.config.glossary, sourceHash: TranslationTransfer.hash(rows), total: rows.count,
            origin: request ? nil : .init(job: job.id, model: job.config.model),
            translations: texts, deliveredPDF: pdf)
    }

    func restartReceiver(_ snapshot: Job) throws -> Job {
        try change(snapshot) { job in
            guard job.config.model == TranslationTransfer.receiver, job.phase == .cancelled else { throw stale }
            job.phase = .paused
        }
    }

    func receive(_ packet: TranslationTransfer, for snapshot: Job) throws -> Job {
        try change(snapshot) { job in
            guard job.phase == .paused, job.config.model == TranslationTransfer.receiver,
                  let origin = packet.origin, !origin.model.isEmpty, origin.model.utf8.count <= 512,
                  job.origin == nil || job.origin == origin, packet.translations.count > job.completed,
                  packet.translations.count <= job.total else { throw TranslationTransfer.mismatch }
            let rows = try allBlocks(job)
            try packet.verify(job.config, rows: rows)
            let workspace = TranslationWorkspace(db: db, job: job)
            var results = [Job.Block]()
            for (index, text) in packet.translations.enumerated() {
                try Task.checkCancellation()
                var row = rows[index]
                if index < job.completed {
                    guard row.translation.map({ Data($0.utf8) }) == text.map({ Data($0.utf8) }) else {
                        throw TranslationTransfer.mismatch
                    }
                    continue
                }
                if row.source.isEmpty {
                    guard text == nil, row.fixed || row.issue != nil else { throw TranslationTransfer.mismatch }
                } else {
                    guard let text else { throw TranslationTransfer.mismatch }
                    row = try row.accepting(text, truncated: false)
                }
                results.append(row)
                job.completed += 1
                if row.issue != nil { job.issues += 1 }
            }
            try Task.checkCancellation()
            try workspace.append(results)
            if let hash = packet.deliveredPDF {
                guard job.completed == job.total, hash.wholeMatch(of: /[a-f0-9]{64}/) != nil else { throw TranslationTransfer.mismatch }
                job.deliveredPDF = hash
            }
            job.origin = origin
            if job.completed == job.total { job.phase = .draft }
        }
    }
}
