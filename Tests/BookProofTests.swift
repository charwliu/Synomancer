import Foundation
import Synchronization

final class ProofFixture: URLProtocol, @unchecked Sendable {
    static let count = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.count.withLock { $0 += 1 }
        precondition(request.url?.host == "fixture.invalid" && request.httpMethod == "POST")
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
        let input = body["input"] as! [[String: String]]
        precondition(body["store"] as? Bool == false && body["max_output_tokens"] as? Int == BookProof.limit)
        precondition(input.count == 2 && input[0]["content"] == BookProof.instruction)
        let segment = try! JSONSerialization.jsonObject(with: Data(input[1]["content"]!.utf8)) as! [String: Any]
        precondition(segment.count == 4 && segment["id"] as? Int == 0 && segment["source"] as? String == "Trial 12")
        precondition(segment["translation"] as? String == "试验 12" && segment["glossary"] as? String == "trial = 试验")
        let headers = ["Content-Type": "text/event-stream", "x-request-id": "request_1"]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let payload = #"""
        data: {"type":"response.output_text.delta","delta":"{\"id\":0,\"translation\":\"试验为期 12 天。\",\"issue\":\"\"}"}

        data: {"type":"response.completed","response":{"usage":{"input_tokens":24,"output_tokens":18}}}
        """# + "\n\n"
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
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
                let output = #"{"id":\#(item.id),"translation":"试验 12"}"#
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
    }
}
