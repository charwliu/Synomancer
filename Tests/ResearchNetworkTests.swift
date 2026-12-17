import Foundation
import ResearchHTTP
import Synchronization

@main
struct ResearchNetworkTests {
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 3 && CommandLine.arguments[1].hasPrefix("dispatch-") {
            try await checkDispatch(CommandLine.arguments[1], URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        for address in ["file:///etc/hosts", "http://example.com", "https://localhost:8080",
                        "https://127.1", "https://127.0.0.1:443", "https://[::1]", "https://[::ffff:127.0.0.1]",
                        "https://10.1.1.1", "https://server.local", "https://example.org/%0A", "https://name:password@example.org/",
                        "https://example.org?token=example", "https://example.org:8443"] {
            do { _ = try ResearchWeb.publicURL(address); fatalError(address) } catch is ResearchFailure {}
        }
        for ip: UInt32 in [0, 0x7f000001, 0x7fffffff, 0x0a010203, 0x64400001, 0x647fffff, 0xa9fe0001,
                           0xac100001, 0xac1fffff, 0xc0a80001, 0xc6120001, 0xc0000201, 0xe0000001, 0xffffffff] {
            precondition(research_public_ipv4(ip) == 0 && !SnapshotHTTP.allowed(ip))
        }
        precondition(research_public_ipv4(0x08080808) == 1)
        let html = "<head><script>private</script></head><p>A &amp; B</p><script>alert(1)</script><div>甲</div>"
        precondition(ResearchWeb.staticText(html) == "A & B\n甲")
        let decoded = try SnapshotHTTP.decode(Data(("HTTP/1.0 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n" + html).utf8))
        precondition(decoded == "A & B\n甲" && SnapshotHTTP.allowed(0x08080808))
        for sample in ["302 Found\r\nLocation: https://example.org", "200 OK\r\nContent-Type: image/png",
                       "200 OK\r\nContent-Type: text/plain\r\nContent-Length: 222",
                       "200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked"] {
            do { _ = try SnapshotHTTP.decode(Data(("HTTP/1.1 " + sample + "\r\n\r\nx").utf8)); fatalError() }
            catch is ResearchFailure {}
        }
        let response = #"["q",[],[],["file:///tmp/a","https://127.0.0.1/","https://example.org/a#s"]]"#
        let articles = try await ResearchWeb.supplement("北区") { url, search in
            if search {
                precondition(url.host == "zh.wikipedia.org")
                return .init(url: url, fetched: Date(), text: #"["",[],[],["https://example.org/wiki/A","https://zh.wikipedia.org/wiki/A","https://zh.wikipedia.org/wiki/A","https://zh.wikipedia.org/other","https://zh.wikipedia.org/wiki/B","https://zh.wikipedia.org/wiki/C"]]"#)
            }
            precondition(url.host == "zh.wikipedia.org" && ["/wiki/A", "/wiki/B"].contains(url.path))
            return .init(url: url, fetched: Date(), text: String(repeating: "例", count: 700) + "北区" + url.path)
        }
        precondition(articles.count == 2 && articles[0].web?.offset == 300 && articles[0].text.contains("北区"))
        print("PASS scoped web search, same-site restriction, deduplication, article cap and Unicode offset")
        let links = try ResearchWeb.searchResults(response)
        precondition(links.map(\.absoluteString) == ["https://example.org/a"])
        let search = try ResearchWeb.searchURL("甲 & 乙")
        precondition(search.host == "zh.wikipedia.org")
        var buffer = [UInt8](repeating: 0, count: 4096)
        buffer.withUnsafeMutableBufferPointer { bytes in
            var transfer = ResearchTransfer(output: bytes.baseAddress, capacity: bytes.count, length: 0,
                                            blocked: 0, cancelled: { 0 })
            let status = research_fetch("https://127.0.0.1/", &transfer, 0)
            precondition(status == -2 && transfer.blocked == 1 && transfer.length == 0)
        }
        print("PASS blocked loopback at socket creation")
        print("PASS web targets, public IPv4 policy, result filtering and static text")

        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        var service = OpenAIService(baseURL: "https://example.org/v1", models: "fixture", enabled: true)
        try OpenAIServices.save([service], in: prefs)
        let endpoint = try ResearchRemote.choices(in: prefs)[0].endpoint
        func make(_ limit: Int, _ text: String = "例子") throws -> ResearchRun {
            try ResearchRun(goal: "目标", acceptance: "条件", sources: [.init(title: "资料", text: text)],
                model: "fixture", budget: 8, remote: .init(service: service.id, endpoint: endpoint, limit: limit))
        }
        var limited = try make(1)
        do { try limited.apply(.approve(limited.approvalID())); fatalError() } catch is ResearchFailure {}
        precondition(limited.rounds == 0)
        let secret = try make(10000, "api_key=private-value")
        do { try ResearchRemote.check(secret, in: prefs); fatalError() } catch is ResearchFailure {}
        for value in [#"{"api_key":"test-value"}"#, #"{"password": "private"}"#, ".env file", "Authorization: Basic abc"] {
            let suspicious = try make(10000, value)
            do { try ResearchRemote.check(suspicious, in: prefs); fatalError() } catch is ResearchFailure {}
        }
        var run = try make(30000)
        try ResearchRemote.check(run, in: prefs)
        do { try run.apply(.start); fatalError() } catch is ResearchFailure {}
        var unsent = run
        try unsent.apply(.approve(unsent.approvalID()))
        try unsent.apply(.notSent(unsent.attempt!.id))
        precondition(unsent.phase == .paused && unsent.reserved == 0)
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
        defer { try? FileManager.default.removeItem(at: path) }
        let one = try ResearchStore(url: path)
        try await one.create(run)
        let approval = try run.approvalID()
        let approved = try await one.update(run, .approve(approval))
        let two = try ResearchStore(url: path)
        do { _ = try await two.update(run, .approve(approval)); fatalError() } catch is ResearchFailure {}
        let persisted = try await two.current(approved)
        precondition(persisted.remote == run.remote && persisted.reserved > 0 && persisted.rounds == 1)
        _ = try await one.claim(approved)
        let paused = try await one.update(approved, .pause)
        precondition(paused.reserved == persisted.reserved)
        let resumed = try await one.update(paused, .resume)
        let next = try await one.update(resumed, .approve(resumed.approvalID()))
        var interruptedBeforeSend = next
        try interruptedBeforeSend.apply(.pause, receipt: .notSent(next.attempt!.id))
        precondition(interruptedBeforeSend.reserved == paused.reserved && interruptedBeforeSend.tokens == 0)
        var interrupted = next
        try interrupted.apply(.failed(next.attempt!.id, "validation failed"),
                              receipt: .finish(next.attempt!.id, "discard", 21, false))
        precondition(interrupted.tokens == 21 && interrupted.reserved == paused.reserved && interrupted.evidence.isEmpty)
        let receipt = ResearchRun.Action.finish(next.attempt!.id, "never apply this text", 42, false)
        let invalid = try await one.update(next, .invalidate, receipt: receipt)
        precondition(invalid.phase == .paused && invalid.needsValidation == true && invalid.evidence.isEmpty)
        precondition(invalid.tokens == 42 && invalid.reserved == paused.reserved)
        do { _ = try await two.update(next, .cancel, receipt: receipt); fatalError() } catch is ResearchFailure {}
        let restored = try await two.update(invalid, .revise(invalid.sources))
        let retry = try await one.update(restored, .approve(restored.approvalID()))
        do { _ = try await one.update(retry, .pause, receipt: receipt); fatalError() } catch is ResearchFailure {}
        let stopped = try await two.update(retry, .cancel, receipt: .discard(retry.attempt!.id, 11))
        precondition(stopped.phase == .cancelled && stopped.tokens == 53 && stopped.reserved == paused.reserved)
        print("PASS revoked content and cancelled attempt settle once without accepting stale receipts")
        do { try await one.clean([stopped, stopped]); fatalError() } catch is ResearchFailure {}
        try await two.clean([stopped])
        let held = try await one.usage()
        precondition(held.pending == paused.reserved && held.terminal == 0)
        for _ in 0..<2 { try await two.settleDeleted(run: run.id, attempt: approved.attempt!.id, used: 17) }
        let cleared = try await one.usage()
        precondition(cleared.pending == 0 && cleared.bytes == 0)
        print("PASS durable single-use approval and interrupted reservation")
        try run.apply(.approve(approval))
        let first = run.attempt!.id
        let pending = run.reserved
        precondition(pending > 2048)
        try run.apply(.failed(first, "no receipt"))
        try run.apply(.resume)
        do { try run.apply(.approve(approval)); fatalError() } catch is ResearchFailure {}
        try run.apply(.approve(run.approvalID()))
        let second = run.attempt!.id
        precondition(first != second && run.reserved > pending)
        try run.apply(.finish(second, #"{"action":"source.fetch","quote":"例子"}"#, 70, false))
        precondition(run.reserved == pending && run.tokens == 70 && run.phase == .plan)
        do { try run.apply(.finish(second, "", 70, false)); fatalError() } catch is ResearchFailure {}
        service.baseURL = "https://changed.example.org"
        try OpenAIServices.save([service], in: prefs)
        do { try ResearchRemote.check(run, in: prefs); fatalError() } catch is ResearchFailure {}
        print("PASS remote approval, stale endpoint, secret rejection, reservations, retries and single settlement")

        if CommandLine.arguments.contains("--public-search") {
            do {
                let page = try await ResearchWeb.fetch(ResearchWeb.searchURL("Swift"), search: true)
                let results = try ResearchWeb.searchResults(page.text)
                guard !results.isEmpty else { throw ResearchFailure("Empty search") }
                print("PASS public search")
                let excerpts = try await ResearchWeb.supplement("Swift")
                guard (1...2).contains(excerpts.count), excerpts.allSatisfy({
                    $0.web?.url.host == "zh.wikipedia.org" && $0.web?.pageDigest.count == 64 &&
                    ResearchRun.valid($0.text, 24000)
                }) else { throw ResearchFailure("No valid public excerpts") }
                print("PASS public same-site supplement", excerpts.count)
                let article = try await ResearchWeb.fetch(ResearchWeb.publicURL("https://www.rfc-editor.org/rfc/rfc2606.txt"), search: false)
                guard article.text.contains("RFC 2606") else { throw ResearchFailure("Unexpected public document") }
                print("PASS public text document")
            } catch {
                print("Public check unavailable", error.localizedDescription)
                exit(2)
            }
        }
    }
}


private final class DispatchFixture: URLProtocol, @unchecked Sendable {
    static let posts = Mutex(0)
    static let mode = Mutex("")
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        precondition(url.host == "api.openai.com" && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        let post = request.httpMethod == "POST"
        let mode = Self.mode.withLock { $0 }
        let id: String
        if post {
            Self.posts.withLock { $0 += 1 }
            let data = request.httpBody ?? request.httpBodyStream.map { stream in
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                return data
            }!
            let body = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(body["store"] as? Bool == true && body["parallel_tool_calls"] as? Bool == false)
            precondition((body["tool_choice"] as? [String: String])?["name"] == "submit_action")
            id = (body["metadata"] as! [String: String])["attempt"]!
        } else {
            precondition(request.httpMethod == "GET" && request.httpBody == nil && request.httpBodyStream == nil)
            id = String(url.lastPathComponent.dropFirst(5))
        }
        let call = ["type":"function_call", "name":"submit_action", "status":"completed",
                    "arguments": #"{"action":"source.fetch","quote":"样本"}"#]
        let response: [String: Any] = [
            "id":"resp_" + id, "model":"fixture-v1", "object":"response", "status":"completed",
            "metadata":["attempt":mode == "wrong" ? "mismatch" : id],
            "usage":["input_tokens":15,"output_tokens":10,"total_tokens":25], "output":[call]
        ]
        var bytes = try! JSONSerialization.data(withJSONObject: response)
        if post {
            bytes = Data()
            for type in mode == "finish" ? ["response.created","response.completed"] : ["response.created"] {
                bytes += Data("data: ".utf8)
                bytes += try! JSONSerialization.data(withJSONObject: ["type":type,"response":response])
                bytes += Data("\n\n".utf8)
            }
        }
        let headers = ["Content-Type":post ? "text/event-stream" : "application/json"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension ResearchNetworkTests {
    private static func checkOrdering(_ db: ResearchStore, _ sample: ResearchRun) async throws {
        let preview = try await db.pendingApproval(sample)
        do {
            _ = try await db.update(sample, .approve(sample.approvalID()), approvalAction: UUID())
            fatalError("unrelated action approved")
        } catch is ResearchFailure {}
        let stillPending = try await db.pendingApproval(sample)
        precondition(preview == stillPending)
        let unsent = try ResearchRun(goal:"撤销", acceptance:sample.acceptance, sources:sample.sources,
                                          model:sample.model, budget:6, remote:sample.remote)
        try await db.create(unsent)
        let accepted = try await db.update(unsent, .approve(unsent.approvalID()))
        let cancelled = try await db.update(accepted, .cancel)
        precondition(cancelled.reserved == 0)
        try await db.delete(cancelled)
        do { try await db.create(unsent); fatalError("deleted task recreated") }
        catch AgentRunStore.Failure.runClosed {}
        let target = sample.remote!
        let bounded = try ResearchRun(goal:sample.goal, acceptance:sample.acceptance, sources:sample.sources,
            model:sample.model, budget:6, remote:.init(service: target.service, endpoint: target.endpoint, limit:5000))
        let activeRun = try ResearchRun(goal:sample.goal, acceptance:sample.acceptance, sources:sample.sources,
            model:sample.model, budget:6, remote:.init(service: target.service, endpoint: target.endpoint, limit:try bounded.estimate()+100))
        try await db.create(activeRun)
        let active = try await db.update(activeRun, .approve(activeRun.approvalID()))
        let old = try await db.claim(active)
        let stopped = try await db.update(active, .pause)
        let resumed = try await db.update(stopped, .resume)
        let blocked = try await db.update(resumed, .blockBudget)
        precondition(blocked.waitingForBudget == true && blocked.phase == .paused)
        try await db.recovery.receive(.init(id:old, finalUsage:25))
        let ready = try await db.project(blocked, permitContent:false)!
        precondition(ready.waitingApproval && ready.attempt == nil && ready.rounds == 1 && ready.tokens == 25)
        print("PASS mismatched approval rollback, released budget returns to approval without dispatch")
        for first in ["usage", "output", "cancel", "done", "changed"] {
            let run = try ResearchRun(goal:first, acceptance:sample.acceptance, sources:sample.sources,
                                      model:sample.model, budget:8, remote:sample.remote)
            try await db.create(run)
            let approved = try await db.update(run, .approve(run.approvalID()))
            let ticket = try await db.claim(approved)
            let payload = try JSONEncoder().encode(ResearchStore.Output(text: #"{"action":"source.fetch","quote":"样本"}"#,
                                                                        truncated:false))
            let result = AgentExecutionReceipt(id: ticket, result: payload)
            let usage = AgentExecutionReceipt(id: ticket, finalUsage: 30)
            var checkpoint = try await db.update(approved, first == "cancel" ? .cancel : .pause)
            if first == "done" {
                checkpoint = try await db.update(checkpoint, .resume)
                for message in [#"{"action":"source.fetch","quote":"原始样本"}"#,
                                #"{"action":"report","claims":[{"kind":"supported","text":"已核对","citations":[1]}]}"#,
                                #"{"action":"verify","verdicts":["supported"]}"#] {
                    let dispatched = try await db.update(checkpoint, .approve(checkpoint.approvalID()))
                    checkpoint = try await db.update(dispatched, .finish(dispatched.attempt!.id, message, 10, false))
                }
                checkpoint = try await db.update(checkpoint, .deliver)
            }
            if first == "changed" {
                checkpoint = try await db.update(checkpoint, .revise([.init(title:"新底本", text:"修改")]))
            }
            let delivery = checkpoint.delivery
            try await db.recovery.receive(first == "usage" ? usage : result)
            let partial = try await db.project(checkpoint, permitContent:true)!
            if first == "usage" {
                precondition(partial.tokens == 30 && partial.reserved == 0 && partial.interruptedUsage == 30)
            } else { precondition(partial.reserved > 0 && partial.tokens == checkpoint.tokens) }
            try await db.recovery.receive(first == "usage" ? result : usage)
            let final = try await db.project(partial, permitContent:true)!
            precondition(final.tokens == checkpoint.tokens + 30 && final.reserved == 0)
            if first == "done" {
                precondition(final.phase == .done && final.delivery == delivery && final.evidence[0].quote == "原始样本")
                let archive = try ResearchArchive.prepare(final)
                precondition(archive.verified)
            } else if first == "changed" || first == "cancel" {
                precondition(final.evidence.isEmpty && final.phase == checkpoint.phase)
            } else {
                precondition(final.evidence.first?.quote == "样本" && final.phase == .plan)
            }
            try await db.recovery.receive(.init(id:ticket, result:payload, finalUsage:30))
            let snapshot = try await db.recovery.store.snapshot(ticket)
            precondition(snapshot.result == nil && snapshot.settledUsage == 30)
            let repeated = try await db.project(final, permitContent:true)!
            precondition(repeated.revision == final.revision && repeated.tokens == final.tokens)
        }
        print("PASS split receipts in either order, withdrawn inputs, terminal settlement and frozen delivery")
    }

    @MainActor static func checkDispatch(_ stage: String, _ path: URL) async throws {
        let db = try ResearchStore(url: path)
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let service = OpenAIService(id: OpenAIService.legacyID, models: "fixture", enabled: true)
        try OpenAIServices.save([service], in: prefs)
        let endpoint = try ResearchRemote.choices(in: prefs)[0].endpoint
        func settings() -> URLSessionConfiguration {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DispatchFixture.self]
            return config
        }
        let keys = ["pending", "unsent", "interrupted", "finish", "deleted", "revoked"]
        if stage == "dispatch-prepare" {
            for key in keys {
                let run = try ResearchRun(goal: key, acceptance: "核验", sources: [.init(title:"材料",text:"原始样本")],
                    model:"fixture", budget:6, remote:.init(service:service.id, endpoint:endpoint, limit:50000,
                        storeResponses:true, nativeAction:true), limits:.init(context:16384, seconds:300, searchBases:[]))
                try await db.create(run)
                let action = try await db.pendingApproval(run)
                if key == "pending" {
                    try Data(action.uuidString.utf8).write(to: path.appendingPathExtension("id"))
                    continue
                }
                let active = try await db.update(run, .approve(run.approvalID()))
                if key == "unsent" { continue }
                DispatchFixture.mode.withLock { $0 = key }
                do {
                    _ = try await ResearchRemote.step(active, store: db, preferences: prefs, settings: settings(), readKey: { _ in "fixture" })
                    precondition(key == "finish")
                } catch { if key == "finish" { throw error } }
                do { _ = try await db.claim(active); fatalError("double dispatch") } catch is ResearchFailure {}
                if key == "deleted" {
                    let cancelled = try await db.update(active, .cancel)
                    try await db.delete(cancelled)
                }
            }
            precondition(DispatchFixture.posts.withLock { $0 } == 4)
            return
        }
        try await db.restoreReceipts()
        let history = try await db.history()
        precondition(history.runs.count == keys.count - 1 && history.damaged == 0)
        let pending = history.runs.first { $0.goal == "pending" }!
        let action = try await db.pendingApproval(pending)
        let saved = try String(contentsOf: path.appendingPathExtension("id"), encoding: .utf8)
        precondition(action.uuidString == saved)
        let profile = try await db.profile(model: pending.model, remote: pending.remote)
        precondition(profile?.0 == 16384 && profile?.1 == true)
        for snapshot in history.runs where snapshot.attempt != nil {
            _ = try await db.recoverInterrupted(snapshot)
        }
        let resumed = try await db.history()
        let items = try await db.lookups()
        precondition(items.count == 3)
        for item in items {
            DispatchFixture.mode.withLock { $0 = "wrong" }
            do {
                try await ResearchRemote.lookup(item, store: db, preferences: prefs, settings: settings(), readKey: { _ in "fixture" })
                fatalError("wrong receipt accepted")
            } catch is ResearchFailure {}
            DispatchFixture.mode.withLock { $0 = "" }
            try await ResearchRemote.lookup(item, store: db, preferences: prefs, settings: settings(), readKey: { _ in "fixture" })
        }
        _ = try await db.project(nil, permitContent: false)
        let usage = try await db.usage()
        precondition(usage.pending == 0)
        for paused in resumed.runs where paused.goal != "pending" {
            let snapshot = paused
            precondition(paused.phase == .paused)
            let result = try await db.project(paused, permitContent: snapshot.goal != "revoked")!
            precondition(result.reserved == 0 && result.tokens == (snapshot.goal == "unsent" ? 0 : 25))
            precondition(result.evidence.count == (["unsent","revoked"].contains(snapshot.goal) ? 0 : 1))
            let replay = try await db.project(result, permitContent: true)!
            precondition(replay.revision == result.revision && replay.tokens == result.tokens)
        }
        precondition(DispatchFixture.posts.withLock { $0 } == 0)
        let fixture = try AgentRunDatabase(url: path)
        try fixture.write("UPDATE agent_actions SET binding='previous-format' WHERE id=?", [.text(action.uuidString)])
        let replacement = try await db.pendingApproval(pending)
        precondition(replacement != action)
        do {
            _ = try await db.update(pending, .approve(pending.approvalID()), approvalAction: action)
            fatalError("Superseded preview authorized a changed prompt")
        } catch is ResearchFailure {}
        let same = try await db.pendingApproval(pending)
        precondition(same == replacement)
        print("PASS prompt upgrade rotates pending approval and rejects stale ID")
        try await checkOrdering(db, pending)
        print("PASS durable approval, pre-send recovery, GET-only lookup, native action, revoked and deleted settlement, no repeat POST")
    }
}
