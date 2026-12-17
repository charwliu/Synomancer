import Foundation
import Synchronization

final class ProofFixture: URLProtocol, @unchecked Sendable {
    static let count = Mutex(0)
    static let mode = Mutex("ok")
    static let attempts = Mutex([String: String]())

    private func reply(_ data: Data, stream: Bool = false) {
        let headers = ["Content-Type": stream ? "text/event-stream" : "application/json", "x-request-id": "request_1"]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func retrieve() {
        precondition(request.httpBody == nil && request.httpBodyStream == nil)
        let id = request.url!.lastPathComponent
        precondition(request.url!.absoluteString == "https://api.openai.com/v1/responses/" + id)
        let attempt = Self.attempts.withLock { $0[id]! }
        let mode = Self.mode.withLock { $0 }
        let text = #"{"id":0,"translation":"补查 12","issue":""}"#
        let message: [String: Any] = ["type": "message", "status": "completed", "role": "assistant",
                                      "content": [["type": "output_text", "text": text]]]
        let object: [String: Any] = [
            "object": "response", "id": mode == "id" ? "resp_wrong" : id, "model": mode == "model" ? "other" : "test",
            "metadata": ["attempt": mode == "attempt" ? "wrong" : attempt],
            "status": mode == "pending" ? "in_progress" : "completed",
            "usage": ["input_tokens": 18, "output_tokens": 12, "total_tokens": mode == "usage" ? 99 : 30],
            "output": [message]
        ]
        reply(try! JSONSerialization.data(withJSONObject: object))
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.count.withLock { $0 += 1 }
        if request.httpMethod == "GET" {
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only")
            return retrieve()
        }
        precondition(request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-only")
        let bytes = request.httpBody ?? request.httpBodyStream.map { stream -> Data in
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            var data = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            return data
        } ?? Data()
        let body = try! JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        if request.url?.host == "api.openai.com" {
            precondition(request.url?.path == "/v1/responses" && body["store"] as? Bool == true)
            let attempt = (body["metadata"] as! [String: String])["attempt"]!
            precondition(UUID(uuidString: attempt) != nil)
            let id = "resp_" + attempt
            Self.attempts.withLock { $0[id] = attempt }
            let event = #"data: {"type":"response.created","response":{"id":"\#(id)","model":"test","metadata":{"attempt":"\#(attempt)"}}}"#
            var stream = event + "\n\n"
            if Self.mode.withLock({ $0 }) == "complete" {
                stream += #"""
                data: {"type":"response.output_text.delta","delta":"{\"id\":0,\"translation\":\"成功 12\",\"issue\":\"\"}"}

                data: {"type":"response.completed","response":{"id":"\#(id)","model":"test","metadata":{"attempt":"\#(attempt)"},"usage":{"input_tokens":20,"output_tokens":10,"total_tokens":30}}}
                """# + "\n\n"
            }
            return reply(Data(stream.utf8), stream: true)
        }
        precondition(request.url?.host == "fixture.invalid" && body["metadata"] == nil)
        let input = body["input"] as! [[String: String]]
        precondition(body["store"] as? Bool == false && body["max_output_tokens"] as? Int == BookProof.limit)
        precondition(input.count == 2 && input[0]["content"] == BookProof.instruction)
        let segment = try! JSONSerialization.jsonObject(with: Data(input[1]["content"]!.utf8)) as! [String: Any]
        precondition(segment.count == 4 && segment["id"] as? Int == 0 && segment["source"] as? String == "Trial 12")
        precondition(segment["translation"] as? String == "试验 12" && segment["glossary"] as? String == "trial = 试验")
        let payload = #"""
        data: {"type":"response.output_text.delta","delta":"{\"id\":0,\"translation\":\"试验为期 12 天。\",\"issue\":\"\"}"}

        data: {"type":"response.completed","response":{"usage":{"input_tokens":24,"output_tokens":18}}}
        """# + "\n\n"
        reply(Data(payload.utf8), stream: true)
    }
    override func stopLoading() {}
}

@main @MainActor
struct BookProofTests {
    static func reject(_ body: () async throws -> Void) async throws {
        do { try await body(); fatalError("Stale operation accepted") } catch is TranslationFailure {}
    }

    static func main() async throws {
        let args = CommandLine.arguments
        let url = URL(fileURLWithPath: args[1])
        let local = try BookTranslationStore(url: url)
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var service = OpenAIService(baseURL: "https://fixture.invalid/v1", models: "test", enabled: true)
        try OpenAIServices.save([service], in: prefs)
        let target = try BookProofRemote.target(ResearchRemote.choices(in: prefs)[0])
        if args[2] == "prepare" {
            let config = BookTranslation.Configuration(book: "fixture", generation: 1, revision: "revision", model: "fixture", glossary: "trial = 试验")
            let blocks = try BookTranslation.Block.split([["Trial 12", "Trial 12", "Trial 12", "Trial 12", "Trial 12", "password=fixture"]])
            var job = try await local.start(config: config, title: "fixture", blocks: blocks, action: UUID())
            job = try await local.begin(job)
            for item in blocks {
                let output = "试验 12"
                job = try await local.commit(job, blockID: item.id, output: output, truncated: false)
            }
            let db = try BookProofStore(url: url, job: job)
            let approval = try await db.preview(1, target: target, limit: 50000)
            _ = try await db.claim(approval)
            print("PASS persisted in-flight reservation")
            return
        }
        let job = try await local.history()[0]
        let a = try BookProofStore(url: url, job: job)
        let b = try BookProofStore(url: url, job: job)
        let recovered = try await a.snapshot()
        let unknown = recovered.rows[1]!
        precondition(unknown.phase == .unknown && recovered.budget.reserved > 0)
        let retry = try await a.preview(1, target: target, limit: 50000)
        precondition(retry.retry == unknown.attempt)
        try await reject { _ = try await a.claim(retry) }
        let outcomes = await withTaskGroup(of: BookProof.Ticket?.self, returning: [BookProof.Ticket].self) { group in
            for db in [a,b] { group.addTask { try? await db.claim(retry, retry: retry.retry) } }
            var successes = [BookProof.Ticket]()
            for await item in group { if let item { successes.append(item) } }
            return successes
        }
        precondition(outcomes.count == 1)
        let second = outcomes[0]
        let active = try await b.snapshot().rows[1]!
        try await b.change(active, .pause)
        let answer = BookProof.Receipt.result(text: #"{"id":1,"translation":"12 天","issue":""}"#, tokens: 90, provider: "test", usable: true)
        try await a.receive(second, answer)
        try await b.receive(second, answer)
        let paused = try await a.snapshot()
        precondition(paused.rows[1]?.phase == .pending && paused.budget.used == 90 && paused.budget.reserved == recovered.budget.reserved)
        let original = try await local.draft(job)
        let pending = try BookProof.edition(original, rows: paused.rows)
        precondition(pending.blocks[1].translation == original[1].translation)
        try await a.change(paused.rows[1]!, .resume)
        let ready = try await a.snapshot().rows[1]!
        try await b.change(ready, .accept)
        try await reject { try await a.change(ready, .edit("旧窗口")) }
        print("PASS restart, explicit retry CAS, pause, staged receipt, single settlement, stale edit rejection")

        let insufficient = try await a.preview(2, target: target, limit: 100)
        try await reject { _ = try await b.claim(insufficient) }
        try await reject { _ = try await a.preview(5, target: target, limit: 50000) }
        let first = try await b.preview(0, target: target, limit: 50000)
        precondition(first.prompt.contains("trial = 试验") && !first.prompt.contains("password"))
        service.sendTemperature.toggle()
        try OpenAIServices.save([service], in: prefs)
        do { try BookProofRemote.check(target, in: prefs); fatalError("Changed settings accepted") } catch is TranslationFailure {}
        service.sendTemperature.toggle()
        try OpenAIServices.save([service], in: prefs)
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [ProofFixture.self]
        func send() async throws {
            try await BookProofRemote.send(first, retry: nil, store: a, validate: {}, preferences: prefs,
                                           settings: settings, readKey: { _ in "test-only" })
        }
        try await send()
        try await reject { try await send() }
        let result = try await a.snapshot()
        precondition(result.budget.used == 132 && result.rows[0]?.suggestion == "试验为期 12 天。")
        precondition(ProofFixture.count.withLock { $0 } == 1)
        let raw = try AgentRunDatabase(url: url)
        let ref = try raw.read("SELECT provider FROM proof_attempts WHERE n=0", []) { $0.text(0) }
        precondition(ref.first! == "request_1")
        print("PASS scoped approval, budget, credential and settings guards, one HTTP fixture request, provider ID")

        let proposal = try await a.preview(2, target: target, limit: 50000)
        let staleBudget = try await b.preview(3, target: target, limit: 50000)
        let sent = try await a.claim(proposal)
        try await reject { _ = try await b.claim(staleBudget) }
        try await b.change(try await b.snapshot().rows[2]!, .edit("用户修订 12"))
        try await a.receive(sent, .result(text: #"{"id":2,"translation":"旧稿 12","issue":""}"#, tokens: 10, provider: nil, usable: true))
        let edited = try await b.snapshot().rows[2]!
        precondition(edited.suggestion == nil && edited.edited == "用户修订 12")
        let cancelled = try await a.claim(a.preview(3, target: target, limit: 50000))
        try await b.change(try await b.snapshot().rows[3]!, .cancel)
        try await a.receive(cancelled, .result(text: #"{"id":3,"translation":"旧稿 12","issue":""}"#, tokens: 20, provider: nil, usable: true))
        let invalid = try await a.claim(a.preview(4, target: target, limit: 50000))
        try await a.receive(invalid, .result(text: #"{"id":4,"translation":"试验 13","issue":"数字"}"#, tokens: 30, provider: nil, usable: true))
        let changed = try await b.snapshot()
        precondition(changed.rows[3]?.phase == .cancelled && changed.rows[3]?.suggestion == nil && changed.budget.used == 192)
        try await reject { try await b.change(changed.rows[4]!, .accept) }
        let draft = try await local.draft(job)
        precondition(draft.allSatisfy { $0.translation == "试验 12" })
        precondition(BookProof.structuralIssue(source: "正文 [1] $x$", candidate: "正文 [1] $z$"))
        precondition(BookProof.structuralIssue(source: "growth -12%", candidate: "增长 12％"))
        precondition(!BookProof.structuralIssue(source: "growth -12%", candidate: "增长 −12％"))
        let edition = try BookProof.edition(draft, rows: changed.rows)
        precondition(edition.blocks[1].translation == "12 天" && edition.blocks[2].translation == "用户修订 12")
        precondition(edition.blocks[4].translation == draft[4].translation && edition.label.contains("待核对"))
        let path = try BookTranslationExport.publish(job, blocks: edition.blocks, parent: url.deletingLastPathComponent(),
                                                     edition: edition.label, digest: edition.digest)
        let revision = try String(contentsOf: path.appending(path: "revision.txt"), encoding: .utf8)
        precondition(revision.contains(edition.digest))
        let complete = try BookProof.edition([draft[0]], rows: [0: .init(id: 0, phase: .accepted, edited: "试验 12")])
        precondition(complete.label == "校对稿")
        let equation = BookTranslation.Block(id: 0, unit: 0, source: "",
            structure: .init(kind: .equation, offset: 8, formula: .atom("x")))
        let unchanged = try BookProof.edition([equation], rows: [0: .init(id: 0, phase: .accepted, edited: "unsupported")])
        precondition(unchanged.blocks[0].translation == nil && unchanged.blocks[0].digest == equation.digest)
        var annotated = draft[0]
        annotated.structure = .init(kind: .note, offset: 0, warning: "检查原注")
        let reviewed = try BookProof.edition([annotated], rows: [0: .init(id: 0, phase: .accepted, edited: "试验 12")])
        precondition(reviewed.label.contains("待核对") && reviewed.blocks[0].issue == "检查原注")
        print("PASS fixed formula and structural review flags survive approval")
        print("PASS budget drift, manual edit and cancellation isolation, late usage, structure guard, immutable original and export")

        try await b.change(changed.rows[4]!, .cancel)
        let pendingRequest = try await b.preview(4, target: target, limit: 50000)
        let unsent = try await b.claim(pendingRequest)
        try await b.receive(unsent, .notSent)
        let released = try await a.snapshot()
        precondition(released.budget == changed.budget)
        let failed = try await b.claim(b.preview(4, target: target, limit: 50000))
        try await b.receive(failed, .unknown)
        let afterError = try await a.snapshot()
        precondition(afterError.rows[4]?.phase == .unknown)
        try await a.change(afterError.rows[4]!, .edit("新文本 12"))
        let revised = try await a.preview(4, target: target, limit: 50000)
        precondition(revised.retry == failed.attempt && revised.prompt.contains("新文本 12"))
        try await reject { _ = try await a.claim(revised) }
        let last = try await a.claim(revised, retry: failed.attempt)
        try await a.receive(failed, .result(text: "bad", tokens: 13, provider: nil, usable: true))
        try await b.receive(last, .result(text: #"{"id":4,"id":4,"translation":"试验 12","issue":""}"#, tokens: 17, provider: nil, usable: true))
        let end = try await a.snapshot()
        precondition(end.rows[4]?.phase == .invalid && end.rows[4]?.edited == "新文本 12")
        precondition(end.budget.used == changed.budget.used + 30 && end.budget.reserved == recovered.budget.reserved)
        print("PASS unsent release, unknown after edit, retry warning, late old receipt and malformed output")

        try await a.change(end.rows[0]!, .cancel)
        let before = try await b.preview(0, target: target, limit: 50000)
        var checks = 0
        try await reject {
            try await BookProofRemote.send(before, retry: nil, store: a, validate: {
                checks += 1
                if checks == 2 { throw TranslationFailure("revoked") }
            }, preferences: prefs, settings: settings, readKey: { _ in "test-only" })
        }
        let unsentSnapshot = try await b.snapshot()
        precondition(unsentSnapshot.budget == end.budget && ProofFixture.count.withLock { $0 } == 1)
        let after = try await b.preview(0, target: target, limit: 50000)
        checks = 0
        try await BookProofRemote.send(after, retry: nil, store: a, validate: {
            checks += 1
            if checks == 3 { throw TranslationFailure("revoked") }
        }, preferences: prefs, settings: settings, readKey: { _ in "test-only" })
        let discarded = try await b.snapshot()
        precondition(discarded.rows[0]?.phase == .invalid && discarded.rows[0]?.suggestion == nil)
        precondition(discarded.budget.used == end.budget.used + 42 && ProofFixture.count.withLock { $0 } == 2)
        print("PASS exact outgoing fields and revocation before dispatch and after response")
        try await reject { _ = try await a.preview(0, target: target, limit: 50000, allowLookup: true) }
        service.baseURL = "https://api.openai.com/v1"
        try OpenAIServices.save([service], in: prefs)
        let official = try BookProofRemote.target(ResearchRemote.choices(in: prefs)[0])
        let normal = try await a.preview(0, target: official, limit: 50000)
        let stored = try await a.preview(0, target: official, limit: 50000, allowLookup: true)
        precondition(normal.id != stored.id && discarded.lookups.isEmpty)
        try await reject {
            try await BookProofRemote.send(stored, retry: nil, store: a, validate: {}, preferences: prefs,
                                           settings: settings, readKey: { _ in "test-only" })
        }
        let interrupted = try await b.snapshot()
        let item = interrupted.lookups[0]
        try raw.write("UPDATE proof_lookups SET data=? WHERE attempt=?", [.blob(Data()), .text(item.id.uuidString)])
        let damaged = try await a.snapshot()
        precondition(damaged.lookups.isEmpty && damaged.budget == interrupted.budget && damaged.rows[0]?.phase == .unknown)
        try raw.write("UPDATE proof_lookups SET data=? WHERE attempt=?", [.blob(try JSONEncoder().encode(item)), .text(item.id.uuidString)])
        print("PASS damaged reference isolated without blocking local rows or releasing budget")
        precondition(item.response == "resp_" + item.id.uuidString && interrupted.rows[0]?.phase == .unknown)
        precondition(ProofFixture.count.withLock { $0 } == 3)
        service.useResponses = false
        try OpenAIServices.save([service], in: prefs)
        try await reject {
            try await BookProofRemote.lookup(item, store: b, validate: {}, preferences: prefs,
                                             settings: settings, readKey: { _ in fatalError("unexpected key lookup") })
        }
        service.useResponses = true
        try OpenAIServices.save([service], in: prefs)
        for mode in ["id", "model", "attempt", "usage", "pending"] {
            ProofFixture.mode.withLock { $0 = mode }
            try await reject {
                try await BookProofRemote.lookup(item, store: b, validate: {}, preferences: prefs,
                                                 settings: settings, readKey: { _ in "test-only" })
            }
            let untouched = try await a.snapshot()
            precondition(untouched.budget == interrupted.budget && untouched.lookups == [item])
        }
        ProofFixture.mode.withLock { $0 = "ok" }
        try await BookProofRemote.lookup(item, store: b, validate: {}, preferences: prefs,
                                         settings: settings, readKey: { _ in "test-only" })
        try await a.reconcile(item, text: "", tokens: 99, usable: false)
        let settled = try await a.snapshot()
        precondition(settled.rows[0]?.suggestion == "补查 12" && settled.rows[0]?.phase == .review)
        precondition(settled.budget.used == discarded.budget.used + 30 && settled.budget.reserved == discarded.budget.reserved)
        precondition(settled.lookups.isEmpty && ProofFixture.count.withLock { $0 } == 9)
        print("PASS explicit storage, interrupted SSE, GET-only receipt, ID/model/attempt/usage guards and single settlement")

        try await a.change(settled.rows[0]!, .cancel)
        let approval = try await a.preview(0, target: official, limit: 50000, allowLookup: true)
        let pausedTicket = try await a.claim(approval)
        try await a.change(try await b.snapshot().rows[0]!, .pause)
        try await a.record(pausedTicket, response: "resp_paused", model: "test")
        let restarted = try BookProofStore(url: url, job: job, process: UUID())
        let restored = try await restarted.snapshot()
        let reference = restored.lookups[0]
        try await restarted.reconcile(reference, text: #"{"id":0,"translation":"恢复 12","issue":""}"#, tokens: 9, usable: true)
        let staged = try await restarted.snapshot()
        precondition(staged.rows[0]?.phase == .pending && staged.budget.used == settled.budget.used + 9)
        try await restarted.change(staged.rows[0]!, .cancel)
        let cancelPreview = try await restarted.preview(0, target: official, limit: 50000, allowLookup: true)
        let cancelTicket = try await restarted.claim(cancelPreview)
        try await restarted.record(cancelTicket, response: "resp_cancelTicket", model: "test")
        try await restarted.receive(cancelTicket, .unknown)
        let awaiting = try await restarted.snapshot()
        try await restarted.change(awaiting.rows[0]!, .cancel)
        try await restarted.reconcile(awaiting.lookups[0], text: #"{"id":0,"translation":"迟到 12","issue":""}"#, tokens: 11, usable: true)
        let final = try await restarted.snapshot()
        precondition(final.rows[0]?.phase == .cancelled && final.rows[0]?.suggestion == nil)
        precondition(final.budget.used == staged.budget.used + 11 && final.lookups.isEmpty)
        print("PASS paused crash recovery and usage-only reconciliation after cancellation")

        ProofFixture.mode.withLock { $0 = "complete" }
        let direct = try await restarted.preview(0, target: official, limit: 50000, allowLookup: true)
        try await BookProofRemote.send(direct, retry: nil, store: restarted, validate: {}, preferences: prefs,
                                       settings: settings, readKey: { _ in "test-only" })
        let finished = try await restarted.snapshot()
        precondition(finished.lookups.isEmpty && finished.rows[0]?.suggestion == "成功 12")
        precondition(finished.budget.used == final.budget.used + 30 && finished.budget.reserved == final.budget.reserved)
        print("PASS endpoint drift before credential read and direct completion cleanup")
        let folder = url.deletingLastPathComponent()
        _ = try await local.migrate(to: folder, bookmark: nil, catalogs: [:])
        let migrated = try await restarted.snapshot()
        precondition(migrated.rows[2]?.edited == "用户修订 12")
        try await restarted.change(migrated.rows[2]!, .edit("再修订 12"))
        let file = folder.appendingPathComponent("fixture/reviewed/00-Chapter 0.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        precondition(text.contains("再修订 12"))
        let saved = try await restarted.snapshot()
        try text.replacingOccurrences(of: "再修订 12", with: "外部编辑 12").write(to: file, atomically: true, encoding: .utf8)
        try await reject { try await restarted.change(saved.rows[2]!, .edit("过期 12")) }
        let externalEdit = try await restarted.snapshot()
        precondition(externalEdit.rows[2]?.edited == "外部编辑 12" && externalEdit.rows[2]?.phase == .edited)
        let translated = folder.appendingPathComponent("fixture/translated/00-Chapter 0.md")
        let originalDraft = try String(contentsOf: translated, encoding: .utf8)
        precondition(externalEdit.rows[1]?.phase == .accepted)
        try originalDraft.replacingOccurrences(of: "试验 12", with: "外部初译 12").write(to: translated, atomically: true, encoding: .utf8)
        let invalidated = try await restarted.snapshot()
        precondition(invalidated.rows[1]?.phase == .edited && invalidated.rows[1]?.warning != nil)
        let events = try await local.steps(job.id, after: 0)
        precondition(events.contains { $0.1.message.contains("已确认") })
        print("PASS changed draft invalidates accepted proof and preserves the approval event")
        let epoch = try await restarted.batchEpoch()
        try await restarted.revokeBatch()
        let revoked = try await a.batchEpoch()
        precondition(epoch != revoked)
        print("PASS task-wide batch revocation across stores")
        print("PASS migrated proof, Markdown save, external edit and stale proof rejection")
    }
}
