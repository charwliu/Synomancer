import Foundation
import ResearchHTTP

@main
struct ResearchNetworkTests {
    @MainActor static func main() async throws {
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
