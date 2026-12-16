import Foundation

@main
struct ResearchTests {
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
        print("PASS stale answers, grounded quotes, blocked delivery, downgrade and recheck, invalid actions, late results")
    }
}
