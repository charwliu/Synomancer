import Foundation
import Darwin

/// Version 2 adds a redacted trace and optional device-local citation locators.
struct ResearchArchive: Identifiable, Sendable {
    struct Item: Codable, Sendable {
        let name, type: String
        let size: Int
        let sha256: String
    }
    struct Manifest: Codable, Sendable {
        let version: Int
        let run_id: UUID
        let exported_at: String
        let status: ResearchRun.Phase
        let checkpoint_kind: String
        let checkpoint_seq: Int
        let files: [Item]
    }
    struct State: Codable, Sendable {
        let run_id: UUID
        let checkpoint_seq: Int
        let status: ResearchRun.Phase
        let title: String
        let rounds, tokens: Int
        let events: [String]
        let omission: String?
        var locators: [Locator]? = nil
    }

    // A device receives only the coordinates and digest of a restricted
    // quotation. Text is resolved against its own authorized original.
    struct Locator: Codable, Sendable {
        let number: Int
        let reference: ReaderKnowledgeReference
        let offset, length: Int
        let digest: String
    }
    struct Binding: Codable, Sendable, Equatable {
        let run_id: UUID
        let round: Int
        let attempt: UUID
        let brief, evidence, acceptance, input: String
    }
    struct Delivery: Codable, Sendable, Equatable {
        let run_id: UUID
        let checkpoint_seq: Int
        let status: ResearchRun.Phase
        let accepted: Binding
        let verification: String
    }
    struct Verification: Codable, Sendable {
        let binding: Binding
        let claims: [ResearchRun.Claim]
        let verdicts: [String]
    }
    struct Citation: Codable, Sendable {
        let number: Int
        let title: String
        let evidence: ResearchRun.Evidence
    }

    let manifest: Manifest
    let state: State
    let files: [String: Data]
    let pairingError: String?
    var id: String { ResearchRun.digest(files["manifest.json"] ?? Data()) }
    var verified: Bool { manifest.checkpoint_kind == "delivery" && pairingError == nil }
    var brief: String? { files["research_brief.md"].flatMap { String(data: $0, encoding: .utf8) } }
    var verification: Verification? { try? Self.decode(files["research_verify.json"]) }
    private static let types = ["state.json": "state", "events.jsonl": "events", "research_brief.md": "brief", "evidence.jsonl": "evidence",
                                "research_verify.json": "verification", "delivery.json": "delivery"]
    private static let invalid = ResearchFailure("运行归档格式不支持，或清单、文件和检查点不一致。")
    static func encode<T: Encodable>(_ value: T) throws -> Data { Data(try ResearchRun.json(value).utf8) }
    private static func decode<T: Codable>(_ data: Data?) throws -> T {
        guard let data else { throw invalid }
        let value = try JSONDecoder().decode(T.self, from: data)
        guard try encode(value) == data else { throw invalid }
        return value
    }

    private static func materials(_ run: ResearchRun) throws -> [String: Data] {
        var lines = Data()
        for (i, item) in run.evidence.enumerated() {
            guard let source = run.source(for: item) else { throw ResearchFailure("证据来源丢失") }
            lines += try encode(Citation(number: i + 1, title: source.title, evidence: item))
            lines.append(10)
        }
        return ["research_brief.md": Data(run.markdown.utf8), "evidence.jsonl": lines]
    }

    static func artifacts(_ run: ResearchRun, sequence: Int) throws -> (delivery: Delivery, files: [String: Data]) {
        guard let review = run.review else { throw invalid }
        var files = try materials(run)
        let binding = Binding(run_id: review.run, round: review.round, attempt: review.attempt,
                              brief: ResearchRun.digest(files["research_brief.md"]!),
                              evidence: ResearchRun.digest(files["evidence.jsonl"]!),
                              acceptance: ResearchRun.digest(Data(run.acceptance.utf8)), input: review.input)
        let verification = try encode(Verification(binding: binding, claims: run.claims, verdicts: review.verdicts))
        let delivery = Delivery(run_id: run.id, checkpoint_seq: sequence, status: .done,
                                accepted: binding, verification: ResearchRun.digest(verification))
        files["research_verify.json"] = verification
        files["delivery.json"] = try encode(delivery)
        return (delivery, files)
    }

    private static func sensitive(_ text: String) -> Bool {
        let pattern = #"(?i)(sk-[a-z0-9_-]{12,}|-----BEGIN [^-]*PRIVATE KEY|bearer\s+\S+|(?:api[_-]?key|password|secret|access_token|authorization|token|signature)["']?\s*[:=]\s*\S+|\.env\b|file:/{1,3}|/(Users|Volumes|private|tmp|home|var|opt|Library|Applications|etc|root|usr|System)/|~/|[a-z]:\\)"#
        return [text, text.removingPercentEncoding ?? text].contains { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    static func trace(_ run: ResearchRun) throws -> Data {
        guard let audit = run.audit, !audit.isEmpty else { return try journal(run) }
        var data = Data()
        for entry in audit {
            data += try encode(entry)
            data.append(10)
        }
        return data
    }

    static func journal(_ run: ResearchRun) throws -> Data {
        let snapshot = try prepare(run, stateOnly: true)
        struct Entry: Encodable {
            let run: UUID
            let sequence: Int
            let event: String
        }
        var result = Data()
        for (index, event) in snapshot.state.events.enumerated() {
            result += try encode(Entry(run: run.id, sequence: index + 1, event: event))
            result.append(10)
        }
        return result
    }

    static func prepare(_ run: ResearchRun, stateOnly: Bool = false, shareLocators: Bool = false, includeTrace: Bool = false) throws -> Self {
        try run.validateCheckpoint()
        let restricted = run.sources.contains { $0.reference != nil } || run.needsValidation == true
        let fields = [run.goal, run.acceptance, run.markdown] + run.sources.map(\.title)
            + run.evidence.map(\.quote) + run.claims.map(\.text)
        let unsafe = fields.contains(where: sensitive)
        var files = [String: Data]()
        var locators = [Locator]()
        let omission: String?
        if restricted || unsafe || stateOnly {
            let excluded = run.sources.indices.filter { run.sources[$0].reference != nil }.map { String($0 + 1) }
            omission = restricted ? "省略简报、核验和受限正文。受限来源编号 " + excluded.joined(separator: "、") :
                unsafe ? "检测到疑似凭据或本机路径，仅保留状态。" : "用户选择仅导出状态。"
            if restricted && !stateOnly && !unsafe && run.needsValidation != true {
                var lines = Data()
                for (i, item) in run.evidence.enumerated() {
                    guard let source = run.source(for: item) else { throw invalid }
                    if let ref = source.reference {
                        if shareLocators, !sensitive(try ResearchRun.json(ref)) {
                            locators.append(.init(number: i + 1, reference: ref, offset: item.offset,
                                length: item.quote.utf8.count, digest: ResearchRun.digest(Data(item.quote.utf8))))
                        }
                    } else {
                        lines += try encode(Citation(number: i + 1, title: source.title, evidence: item))
                        lines.append(10)
                    }
                }
                if !lines.isEmpty { files["evidence.jsonl"] = lines }
            }
        } else if let frozen = run.delivery {
            let result = try artifacts(run, sequence: run.revision)
            guard result.delivery == frozen else { throw invalid }
            files = result.files
            omission = nil
        } else {
            if !run.evidence.isEmpty { files = try materials(run) }
            omission = run.phase == .done ? "历史交付没有冻结的配对凭据。" : "尚未正式交付，缺少正式核验及交付清单。"
        }
        // Never export free-form errors, model prompts, local references or answer history.
        let events = run.events.filter { event in
            event.range(of: #"^第 [0-9]+ 轮 · (RESEARCH|PLAN|VERIFY) · [A-F0-9-]{36}$"#, options: .regularExpression) != nil
        }
        let state = State(run_id: run.id, checkpoint_seq: run.revision, status: run.phase,
                          title: unsafe || restricted || stateOnly ? "研究任务" : run.goal,
                          rounds: run.rounds, tokens: run.tokens, events: events, omission: omission,
                          locators: locators.isEmpty ? nil : locators)
        files["state.json"] = try encode(state)
        if includeTrace, run.audit?.isEmpty == false {
            let log = try trace(run)
            if log.count <= 524288 { files["events.jsonl"] = log }
        }
        let items = files.keys.sorted().map { name in
            Item(name: name, type: types[name]!, size: files[name]!.count, sha256: ResearchRun.digest(files[name]!))
        }
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let manifest = Manifest(version: includeTrace || !locators.isEmpty ? 2 : 1, run_id: run.id, exported_at: clock.string(from: Date()),
                                status: run.phase, checkpoint_kind: omission == nil ? "delivery" : "partial",
                                checkpoint_seq: run.revision, files: items)
        files["manifest.json"] = try encode(manifest)
        return try inspect(files)
    }

    private static func parse(_ data: Data?) throws -> Manifest {
        let manifest: Manifest = try decode(data)
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard [1, 2].contains(manifest.version), clock.date(from: manifest.exported_at) != nil, ["partial","delivery"].contains(manifest.checkpoint_kind),
              manifest.checkpoint_seq >= 0, manifest.files.count <= types.count,
              Set(manifest.files.map(\.name)).count == manifest.files.count,
              manifest.files.allSatisfy({ types[$0.name] == $0.type && (1...524288).contains($0.size) }),
              manifest.files.contains(where: { $0.name == "state.json" }) else { throw invalid }
        return manifest
    }

    static func inspect(_ files: [String: Data]) throws -> Self {
        let manifest = try parse(files["manifest.json"])
        guard files.count == manifest.files.count + 1 else { throw invalid }
        for item in manifest.files {
            guard let data = files[item.name], data.count == item.size,
                  ResearchRun.digest(data) == item.sha256 else { throw invalid }
        }
        let state: State = try decode(files["state.json"])
        guard state.run_id == manifest.run_id, state.status == manifest.status,
              state.checkpoint_seq == manifest.checkpoint_seq, (0...100).contains(state.rounds),
              (0...state.rounds * 65536).contains(state.tokens) else { throw invalid }
        if manifest.version == 1 && (state.locators != nil || files["events.jsonl"] != nil) { throw invalid }
        if let locators = state.locators {
            guard manifest.checkpoint_kind == "partial", locators.count <= 24,
                  Set(locators.map(\.number)).count == locators.count,
                  locators.allSatisfy({ (1...24).contains($0.number) && (0..<24000).contains($0.offset)
                    && (1...1500).contains($0.length) && $0.digest.utf8.count == 64 }) else { throw invalid }
        }
        var error: String?
        if manifest.checkpoint_kind == "delivery" {
            guard manifest.status == .done, state.omission == nil else { throw invalid }
            if let data = files["delivery.json"] {
                let delivery: Delivery = try decode(data)
                guard delivery.run_id == state.run_id, delivery.checkpoint_seq == state.checkpoint_seq,
                      delivery.status == .done else { throw invalid }
                error = pairing(delivery, rounds: state.rounds, files: files)
            } else { error = "缺少交付清单。" }
        } else if files["delivery.json"] != nil { throw invalid }
        return Self(manifest: manifest, state: state, files: files, pairingError: error)
    }

    private static func pairing(_ delivery: Delivery, rounds: Int, files: [String: Data]) -> String? {
        guard let brief = files["research_brief.md"], let evidence = files["evidence.jsonl"],
              let result = files["research_verify.json"], let verification: Verification = try? decode(result) else {
            return "缺少简报、证据或可读的核验结果。"
        }
        let binding = delivery.accepted
        guard binding.run_id == delivery.run_id, binding == verification.binding else { return "核验身份或输入绑定不匹配。" }
        guard binding.brief == ResearchRun.digest(brief), binding.evidence == ResearchRun.digest(evidence),
              delivery.verification == ResearchRun.digest(result) else { return "交付产物摘要不匹配。" }
        func validDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard binding.round == rounds, rounds > 0, validDigest(binding.acceptance), validDigest(binding.input),
              String(data: brief, encoding: .utf8) != nil else { return "核验记录或简报不可用。" }
        let rows = evidence.split(separator: 10)
        let citations = rows.compactMap { try? decode(Data($0)) as Citation }
        let groups = Dictionary(grouping: citations, by: \.evidence.source)
        guard (1...24).contains(rows.count), citations.count == rows.count, groups.count <= 8,
              groups.values.allSatisfy({ $0.count <= 3 && Set($0.map(\.evidence.version)).count == 1 }),
              rows.enumerated().allSatisfy({ index, line in
            guard let citation: Citation = try? decode(Data(line)) else { return false }
            return citation.number == index + 1 && validDigest(citation.evidence.version)
                && citation.evidence.offset >= 0 && ResearchRun.valid(citation.evidence.quote, 1500)
        }), (1...16).contains(verification.claims.count), verification.claims.count == verification.verdicts.count,
            Set(verification.claims.flatMap(\.citations)) == Set(1...rows.count),
            zip(verification.claims, verification.verdicts).allSatisfy({ claim, verdict in
                claim.citations.count >= (claim.kind == .conflict ? 2 : claim.kind == .supported ? 1 : 0)
                    && Set(claim.citations).count == claim.citations.count
                    && ResearchRun.Claim.Kind(rawValue: verdict) != nil && (claim.kind == .unknown || claim.kind.rawValue == verdict)
                    && claim.citations.allSatisfy { (1...rows.count).contains($0) }
                    && (claim.kind != .conflict || Set(claim.citations.map { citations[$0 - 1].evidence.source }).count >= 2)
            }) else { return "证据编号或逐条判定不完整。" }
        return nil
    }

    func exportWorkspace(to parent: URL) throws -> URL {
        let root = parent.appendingPathComponent(".agent_workspace", isDirectory: true)
        try Self.directory(root)
        return try export(to: root)
    }

    static func directory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let fd = open(url.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        close(fd)
    }

    func export(to parent: URL) throws -> URL {
        let fm = FileManager.default
        let target = parent.appendingPathComponent(state.run_id.uuidString, isDirectory: true)
        guard !fm.fileExists(atPath: target.path) else { throw ResearchFailure("所选目录已有该运行的归档，请选择其他目录。") }
        let stage = parent.appendingPathComponent(".research-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        for (name, data) in files {
            try data.write(to: stage.appendingPathComponent(name), options: .withoutOverwriting)
        }
        guard try Self.load(stage).id == id else { throw Self.invalid }
        try fm.moveItem(at: stage, to: target)
        return target
    }

    static func load(_ directory: URL) throws -> Self {
        guard directory.isFileURL else { throw invalid }
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw invalid }
        defer { close(root) }
        func readFile(_ name: String, limit: Int) throws -> Data {
            let fd = openat(root, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit,
                  let bytes = try handle.read(upToCount: limit + 1), bytes.count == info.st_size else { throw invalid }
            return bytes
        }
        let data = try readFile("manifest.json", limit: 16384)
        let manifest = try parse(data)
        var files = ["manifest.json": data]
        for item in manifest.files { files[item.name] = try readFile(item.name, limit: item.size) }
        return try inspect(files)
    }
}

actor ResearchArchiveStore {
    private let database: AgentRunDatabase

    init(url: URL) throws {
        database = try AgentRunDatabase(url: url)
        try database.write("CREATE TABLE IF NOT EXISTS research_archives(id TEXT PRIMARY KEY, files BLOB NOT NULL)", [])
    }

    func save(_ archive: ResearchArchive) throws {
        let checked = try ResearchArchive.inspect(archive.files)
        try database.write("INSERT OR IGNORE INTO research_archives VALUES (?, ?)",
                           [.text(checked.id), .blob(try PropertyListEncoder().encode(checked.files))])
    }

    func history() throws -> (snapshots: [ResearchArchive], damaged: Int) {
        let rows: [ResearchArchive?] = try database.read("SELECT id, files FROM research_archives ORDER BY rowid DESC", []) { row in
            guard let data = row.blob(1),
                  let files = try? PropertyListDecoder().decode([String: Data].self, from: data),
                  let archive = try? ResearchArchive.inspect(files), archive.id == row.text(0) else { return nil }
            return archive
        }
        return (rows.compactMap { $0 }, rows.filter { $0 == nil }.count)
    }

    func remove(_ id: String) throws {
        try database.write("DELETE FROM research_archives WHERE id = ?", [.text(id)])
    }
}
