import Foundation

@main
struct ResearchTests {
    private static func checkLimitsAndCorrections(_ sample: ResearchRun, base: UUID) throws {
        func create(context: Int = 32768, seconds: Int = 60, library: UUID) throws -> ResearchRun {
            try ResearchRun(goal: sample.goal, acceptance: sample.acceptance, sources: [sample.sources[0]],
                            model: "fixture", budget: 8,
                            limits: .init(context: context, seconds: seconds, searchBases: [library]))
        }
        do { _ = try create(library: UUID()); fatalError() } catch is ResearchFailure {}
        do { _ = try create(context: 4095, library: base); fatalError() } catch is ResearchFailure {}
        do { _ = try create(seconds: 59, library: base); fatalError() } catch is ResearchFailure {}
        var current = try create(library: base)
        try current.apply(.block("等待环境"))
        precondition(current.blocked == true && current.rounds == 0 && current.attempt == nil)
        try current.apply(.extendTime)
        precondition(current.remainingTime == 360)
        try current.apply(.resume)
        func step(_ response: String) throws {
            try current.apply(.start)
            try current.apply(.finish(current.attempt!.id, response, 5, false))
            try current.validateCheckpoint()
        }
        try step(#"{"action":"source.fetch","quote":"减少了 20%"}"#)
        try step(#"{"action":"report","claims":[{"kind":"supported","text":"减少","citations":[1]},{"kind":"unknown","text":"原因未明","citations":[]}]}"#)
        try step(#"{"action":"verify","verdicts":["supported","unknown"]}"#)
        precondition(current.phase == .deliver)
        do { try current.apply(.removeClaim(0)); fatalError() } catch is ResearchFailure {}
        try current.apply(.removeClaim(1))
        precondition(current.review == nil && current.claims.count == 1 && current.phase == .verify)
        do { try current.apply(.deliver); fatalError() } catch is ResearchFailure {}
        try step(#"{"action":"verify","verdicts":["supported"]}"#)
        try current.apply(.deliver)
        try current.validateCheckpoint()
        print("PASS scoped budgets, blocked resume and re-verification after claim removal")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        let path = URL(fileURLWithPath: args[1])
        let store = try ResearchStore(url: path)
        let a = "2025 年北区试验显示，方案 A 使平均耗时减少了 20%。"
        let b = "2025 年南区试验显示，方案 A 使平均耗时增加了 10%。"
        let base = UUID()
        let ref = ReaderKnowledgeReference(base: base, entry: .init(id: UUID(), member: .note(UUID())),
            revision: UUID().uuidString, unit: 10, passage: 10 + a.utf8.count, start: 0, label: "段落 1")
        let book = ReaderKnowledgeReference(base: base, entry: .init(id: UUID(), member: .book(String(repeating: "a", count: 64), 2)),
            revision: "fixture-v3", unit: 1, passage: 0, start: 200, label: "第 2 页")
        let run = try ResearchRun(goal: "两地试验对方案 A 的耗时影响是否一致？", acceptance: "对照两地结果，说明分歧。",
                                  sources: [.init(title: "北区", text: a, reference: ref), .init(title: "南区", text: b, reference: book)],
                                  model: args.count > 3 ? args[3] : "fixture", budget: 6)
        if args[2] == "prepare" {
            try checkLimitsAndCorrections(run, base: base)
            try await store.create(run)
            _ = try await store.update(run, .start)
            return
        }
        if args[2] == "recover" {
            let old = try await store.history().runs[0]
            let paused = try await store.update(old, .recover)
            precondition(paused.phase == .paused && paused.rounds == 1 && paused.attempt == nil)
            let retry = try await store.update(paused, .resume)
            let new = try await store.update(retry, .start)
            precondition(new.rounds == 2 && new.attempt?.id != old.attempt?.id)
            print("PASS process restart and explicit retry")
            return
        }
        try await store.create(run)
        var current = run
        if args.count > 3 {
            let cache = SpeechCacheAccess.Configuration(path: args[2], bookmark: nil)
            while current.runnable || (current.phase == .paused && current.review != nil && current.rounds < current.budget) {
                if current.phase == .paused { current = try await store.update(current, .downgrade) }
                current = try await store.update(current, .start)
                guard current.attempt != nil else { break }
                let action = try await ResearchModel.step(current, cache: cache)
                FileHandle.standardError.write(Data("\(action)\n".utf8))
                current = try await store.update(current, action)
            }
            guard current.phase == .deliver, current.claims.contains(where: { $0.kind == .conflict }) else { throw ResearchFailure(current.reason ?? "未能交付") }
            current = try await store.update(current, .deliver)
            print(current.markdown)
            print("PASS real KernStride research", current.rounds, current.tokens)
            return
        }
        func finish(_ json: String, _ truncated: Bool = false) async throws {
            current = try await store.update(current, .start)
            current = try await store.update(current, .finish(current.attempt!.id, json, 10, truncated))
        }
        try await finish(#"{"action":"ask","question":"年份？"}"#)
        let waiting = current
        let answer = ResearchRun.Action.answer(current.question!.id, "2025")
        current = try await store.update(waiting, answer)
        let second = try ResearchStore(url: path)
        do { _ = try await second.update(waiting, answer); fatalError() } catch is ResearchFailure {}
        for quote in [a, b] { try await finish(#"{"action":"source.fetch","quote":"\#(quote)"}"#) }
        try await finish(#"{"action":"report","claims":[{"kind":"conflict","text":"两地结论相反","citations":[1,2]}]}"#)
        try await finish(#"{"action":"verify","verdicts":["unknown"]}"#)
        precondition(current.phase == .paused)
        do { _ = try await store.update(current, .deliver); fatalError() } catch is ResearchFailure {}
        current = try await store.update(current, .downgrade)
        try await finish(#"{"action":"verify","verdicts":["unknown"]}"#)
        current = try await store.update(current, .deliver)
        let saved = try await second.history().runs[0]
        precondition(saved.manifest != nil && saved.phase == .done && saved.tokens == 60 && saved.markdown.contains("待核实"))
        precondition(saved.markdown.contains("原文 UTF-8 偏移 10") && saved.markdown.contains("段内 UTF-8 偏移 200"))
        precondition(saved.sources.map(\.reference) == [ref, book])
        let webID = UUID()
        let web = ReaderKnowledgeReference(base: base, entry: .init(id: UUID(), member: .web(webID)),
            revision: "web-digest", unit: 0, passage: 0, start: 32, label: "https://example.org/article")
        var webFixture = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
        var webSources = webFixture["sources"] as! [[String: Any]]
        webSources[0]["reference"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(web))
        webFixture["sources"] = webSources
        let webRun = try JSONDecoder().decode(ResearchRun.self, from: JSONSerialization.data(withJSONObject: webFixture))
        precondition(webRun.markdown.contains("网页快照 \(webID) · https://example.org/article · 摘要 web-digest · UTF-8 偏移 32"))
        let oldSource = ResearchRun.Source(title: "旧版手动资料", text: a)
        let json = try ResearchRun.json(oldSource)
        precondition(!json.contains("reference"))
        let decoded = try JSONDecoder().decode(ResearchRun.Source.self, from: Data(json.utf8))
        precondition(decoded.reference == nil)
        print("PASS source bindings, original offsets and compatibility with manual sources")
        var altered = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
        altered["manifest"] = "invalid"
        let mismatch = try JSONDecoder().decode(ResearchRun.self, from: JSONSerialization.data(withJSONObject: altered))
        do { try mismatch.validateCheckpoint(); fatalError() } catch is ResearchFailure {}
        for field in ["attempt", "run", "input", "round"] {
            var record = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as! [String: Any]
            var review = record["review"] as! [String: Any]
            if field == "round" { review[field] = 1 } else { review[field] = UUID().uuidString }
            record["review"] = review
            let rewritten = try JSONDecoder().decode(ResearchRun.Review.self, from: JSONSerialization.data(withJSONObject: review))
            record["manifest"] = try ResearchRun.digest(Data(ResearchRun.json(rewritten).utf8))
            let changed = try JSONDecoder().decode(ResearchRun.self, from: JSONSerialization.data(withJSONObject: record))
            do { try changed.validateCheckpoint(); fatalError("Accepted mismatched verifier") } catch is ResearchFailure {}
        }
        try await store.delete(saved)
        do { _ = try await second.current(saved); fatalError() } catch is ResearchFailure {}
        let remaining = try await second.history().runs
        precondition(remaining.isEmpty)
        let race = try ResearchRun(goal: "竞争测试", acceptance: "只允许一次", sources: run.sources, model: "fixture", budget: 5)
        try await store.create(race)
        let winners = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for connection in [store, second] {
                group.addTask { (try? await connection.update(race, .start)) != nil }
            }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        precondition(winners == 1)
        let damaged = try AgentRunDatabase(url: path)
        altered["budget"] = -1
        let invalid = try JSONSerialization.data(withJSONObject: altered)
        try damaged.write("INSERT INTO offline_research VALUES (?, ?)", [.text(saved.id.uuidString), .blob(invalid)])
        let history = try await store.history()
        precondition(history.damaged == 1 && history.runs.count == 1)
        let active = history.runs[0]
        precondition(active.rounds == 1)
        do { try await store.delete(active); fatalError() } catch is ResearchFailure {}
        print("PASS concurrent dispatch, verifier identity, digest mismatch, terminal deletion")
        for (raw, truncated) in [(#"{"action":"run.exec","command":"x"}"#, false),
                                (#"{"action":"source.fetch","quote":"改写"}"#, false),
                                (#"{"action":"run.exec","action":"ask","question":"x"}"#, false),
                                (#"{"action":"ask","question":"a","extra":0}"#, false),
                                (#"{"action":"ask","question":"a"}"#, true), ("[]", false)] {
            var test = run
            try test.apply(.start)
            try test.apply(.finish(test.attempt!.id, raw, 20, truncated))
            precondition(test.phase == .paused && test.rounds == 1 && test.evidence.isEmpty)
        }
        var exhausted = run
        for _ in 0..<run.budget {
            try exhausted.apply(.start)
            try exhausted.apply(.pause)
            if exhausted.rounds < run.budget { try exhausted.apply(.resume) }
        }
        do { try exhausted.apply(.resume); fatalError() } catch is ResearchFailure {}
        try exhausted.apply(.extend)
        try exhausted.apply(.resume)
        try exhausted.apply(.start)
        precondition(exhausted.rounds == 7 && exhausted.budget == 11)
        var test = run
        try test.apply(.start)
        let id = test.attempt!.id
        try test.apply(.cancel)
        do { try test.apply(.finish(id, "", 10, false)); fatalError() } catch is ResearchFailure {}
        current = try ResearchRun(goal: run.goal, acceptance: run.acceptance, sources: run.sources, model: "fixture", budget: 24)
        try await store.create(current)
        for quote in [a, b] { try await finish(#"{"action":"source.fetch","quote":"\#(quote)"}"#) }
        let search = #"{"action":"source.search","query":"试验样本量"}"#
        try await finish(search)
        let pending = try await second.current(current)
        precondition(pending.phase == .paused && pending.searchQuery == "试验样本量" && pending.attempt == nil)
        do { _ = try await store.update(pending, .revise(pending.sources)); fatalError() } catch is ResearchFailure {}
        do { _ = try await store.update(pending, .revise([run.sources[0], run.sources[0]])); fatalError() } catch is ResearchFailure {}
        current = try await store.update(pending, .revise(run.sources + [.init(title: "样本", text: "各 20 例")]))
        precondition(current.evidence.count == 2 && current.rounds == 3 && current.tokens == 30 && current.searchQuery == nil)
        try await finish(#"{"action":"source.fetch","quote":"各 20 例"}"#)
        let report = #"{"action":"report","claims":[{"kind":"conflict","text":"方向不同","citations":[1,2,3]}]}"#
        try await finish(report)
        try await finish(search)
        precondition(current.searchCount == 2 && current.phase == .paused)
        current = try await store.update(current, .resume)
        try await finish(#"{"action":"verify","verdicts":["conflict"]}"#)
        let ready = current
        precondition(ready.phase == .deliver)
        var replanned = ready
        try replanned.apply(.replan)
        precondition(replanned.evidence.count == ready.evidence.count && replanned.claims.isEmpty && replanned.review == nil)
        do { try replanned.apply(.deliver); fatalError() } catch is ResearchFailure {}
        current = try await store.update(ready, .invalidate)
        precondition(current.needsValidation == true && current.review == nil && current.claims.isEmpty && current.evidence.isEmpty)
        do { _ = try await second.update(ready, .deliver); fatalError() } catch is ResearchFailure {}
        do { _ = try await store.update(current, .resume); fatalError() } catch is ResearchFailure {}
        current = try await store.update(current, .revise(run.sources))
        precondition(current.id == ready.id && current.rounds == ready.rounds && current.phase == .research)
        for quote in [a, b] { try await finish(#"{"action":"source.fetch","quote":"\#(quote)"}"#) }
        try await finish(search)
        current = try await store.update(current, .resume)
        try await finish(search)
        precondition(current.phase == .paused && current.searchCount == 3 && current.searchQuery == nil)
        var changed = run.sources
        changed[1] = .init(title: "改版", text: "新版本")
        current = try await store.update(current, .revise(changed))
        precondition(current.evidence.count == 1 && current.claims.isEmpty)
        print("PASS plan and verifier searches, persisted query, request cap, partial reuse and revoked delivery")
        print("PASS stale answers, grounded quotes, blocked delivery, downgrade and recheck, invalid actions, late results")
    }
}
