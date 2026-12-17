import Foundation

@main
struct ResearchArchiveTests {
    typealias Archive = ResearchArchive
    static func reject(_ action: () throws -> Void) {
        do { try action(); fatalError("Unexpected success") } catch {}
    }

    static func rewrite(_ data: Data, _ change: (inout [String: Any]) -> Void) throws -> Data {
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        change(&json)
        return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func rehash(_ files: inout [String: Data]) throws {
        let updated = try rewrite(files["manifest.json"]!) { manifest in
            var items = manifest["files"] as! [[String: Any]]
            for i in items.indices {
                let data = files[items[i]["name"] as! String]!
                items[i]["sha256"] = ResearchRun.digest(data)
                items[i]["size"] = data.count
            }
            manifest["files"] = items
        }
        files["manifest.json"] = updated
    }

    static func main() async throws {
        var multiple = try ResearchRun(goal: "样本", acceptance: "证据", sources: [.init(title: "北", text: "甲乙"),
                                      .init(title: "南", text: "丙")], model: "fixture", budget: 6)
        for json in [#"{"action":"source.fetch","quotes":[{"quote":"甲","scope":"北","period":"1","limitation":"小"},{"quote":"乙","scope":"北","period":"2","limitation":"小"}]}"#,
                     #"{"action":"source.fetch","quote":"丙"}"#,
                     #"{"action":"report","claims":[{"kind":"conflict","text":"不同","citations":[1,2,3]}]}"#,
                     #"{"action":"verify","verdicts":["conflict"]}"#] {
            try multiple.apply(.start)
            try multiple.apply(.finish(multiple.attempt!.id, json, 1, false))
        }
        try multiple.apply(.deliver)
        let multi = try Archive.prepare(multiple)
        let entries = try multi.files["evidence.jsonl"]!.split(separator: 10).map {
            try JSONDecoder().decode(Archive.Citation.self, from: Data($0))
        }
        precondition(multi.verified && entries.map(\.title) == ["北", "北", "南"] && entries[1].evidence.period == "2")
        print("PASS multi-passage archive binds titles and metadata by source ID")
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let url = root.appending(path: "test.sqlite")
        let db = try ResearchStore(url: url)
        var run = try ResearchRun(goal: "试验结果", acceptance: "引述事实", sources: [.init(title: "样本", text: "减少 5%。不导出的额外文本")],
                                  model: "fixture", budget: 6)
        try await db.create(run)
        for action in [#"{"action":"source.fetch","quote":"减少 5%"}"#,
                       #"{"action":"report","claims":[{"kind":"supported","text":"减少 5%","citations":[1]}]}"#,
                       #"{"action":"verify","verdicts":["supported"]}"#] {
            run = try await db.update(run, .start)
            run = try await db.update(run, .finish(run.attempt!.id, action, 9, false))
        }
        let pending = try Archive.prepare(run)
        precondition(!pending.verified && pending.state.status == .deliver && pending.files["delivery.json"] == nil)
        let store = try ResearchArchiveStore(url: url)
        try await store.save(pending)
        run = try await db.update(run, .deliver)
        let restored = try await ResearchStore(url: url).current(run)
        let delivered = try Archive.prepare(restored)
        precondition(delivered.verified && delivered.state.checkpoint_seq == pending.state.checkpoint_seq + 1)
        precondition(!delivered.files.values.contains { String(decoding: $0, as: UTF8.self).contains("额外文本") })
        let journal = try Archive.journal(restored)
        let events = String(decoding: journal, as: UTF8.self)
        precondition(events.split(separator: "\n").count == 3 && !events.contains(run.goal) && !events.contains("减少"))
        let partial = try Archive.prepare(restored, stateOnly: true)
        precondition(!partial.verified && partial.state.status == .done && partial.files.count == 2)
        if CommandLine.arguments.count == 3 {
            _ = try delivered.export(to: URL(fileURLWithPath: CommandLine.arguments[2]))
        }
        let legacy = try rewrite(JSONEncoder().encode(restored)) { $0.removeValue(forKey: "delivery") }
        let historical = try Archive.prepare(JSONDecoder().decode(ResearchRun.self, from: legacy))
        precondition(!historical.verified && historical.state.status == .done && historical.brief != nil)
        let directory = try delivered.export(to: root)
        reject { _ = try delivered.export(to: root) }
        let loaded = try Archive.load(directory)
        precondition(loaded.id == delivered.id && loaded.verified)
        try await store.save(loaded)
        try await store.save(loaded)
        try await store.save(partial)
        let reopened = try ResearchArchiveStore(url: url)
        let history = try await reopened.history()
        precondition(history.snapshots.count == 3 && history.damaged == 0)
        print("PASS partial, frozen delivery, state-only DONE, export, restart, deduplication")

        var drift = delivered.files
        drift["state.json"] = try rewrite(drift["state.json"]!) { $0["rounds"] = 4 }
        try rehash(&drift)
        let staleRound = try Archive.inspect(drift)
        precondition(!staleRound.verified && staleRound.pairingError != nil)
        for field in ["run_id", "round", "attempt", "acceptance", "brief", "evidence", "input"] {
            var files = delivered.files
            files["research_verify.json"] = try rewrite(files["research_verify.json"]!) { result in
                var binding = result["binding"] as! [String: Any]
                if field == "round" { binding[field] = 100 } else { binding[field] = UUID().uuidString }
                result["binding"] = binding
            }
            let digest = ResearchRun.digest(files["research_verify.json"]!)
            files["delivery.json"] = try rewrite(files["delivery.json"]!) { $0["verification"] = digest }
            try rehash(&files)
            let mismatch = try Archive.inspect(files)
            precondition(!mismatch.verified && mismatch.pairingError != nil && mismatch.brief == delivered.brief)
        }
        for name in ["research_brief.md", "evidence.jsonl"] {
            var files = delivered.files
            files[name]!.append(32)
            try rehash(&files)
            let stale = try Archive.inspect(files)
            precondition(!stale.verified && stale.pairingError != nil)
        }
        var omitted = delivered.files
        omitted.removeValue(forKey: "research_verify.json")
        omitted["manifest.json"] = try rewrite(omitted["manifest.json"]!) { manifest in
            manifest["files"] = (manifest["files"] as! [[String: Any]]).filter { $0["name"] as? String != "research_verify.json" }
        }
        let incomplete = try Archive.inspect(omitted)
        precondition(!incomplete.verified && incomplete.brief != nil && incomplete.pairingError != nil)
        for name in ["state.json","delivery.json"] {
            var files = delivered.files
            files[name] = try rewrite(files[name]!) { $0["checkpoint_seq"] = 0 }
            try rehash(&files)
            reject { _ = try Archive.inspect(files) }
        }
        print("PASS rehashed identity and input mismatches, state and delivery checkpoint drift")

        for bad in ["version", "duplicate", "../escape", "/absolute", "sha256", "size"] {
            var files = delivered.files
            files["manifest.json"] = try rewrite(files["manifest.json"]!) { manifest in
                var items = manifest["files"] as! [[String: Any]]
                switch bad {
                case "version": manifest["version"] = 99
                case "duplicate": items.append(items[0])
                case "sha256": items[0]["sha256"] = "wrong"
                case "size": items[0]["size"] = Int.max
                default: items[0]["name"] = bad
                }
                manifest["files"] = items
            }
            reject { _ = try Archive.inspect(files) }
        }
        let file = directory.appending(path: "evidence.jsonl")
        let other = root.appending(path: "outside")
        try FileManager.default.moveItem(at: file, to: other)
        reject { _ = try Archive.load(directory) }
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        reject { _ = try Archive.load(directory) }
        let different = try ResearchArchiveStore(url: root.appending(path: "separate.sqlite"))
        let separate = try await different.history()
        precondition(separate.snapshots.isEmpty)
        let damaged = try AgentRunDatabase(url: url)
        try damaged.write("INSERT INTO research_archives VALUES (?, ?)", [.text("bad"), .blob(Data([1]))])
        let preserved = try await reopened.history()
        precondition(preserved.damaged == 1 && preserved.snapshots.count == 3)
        precondition(preserved.snapshots.contains { $0.id == loaded.id && $0.verified })
        try await reopened.remove(loaded.id)
        let remaining = try await store.history()
        precondition(remaining.snapshots.count == 2 && FileManager.default.fileExists(atPath: other.path))
        print("PASS corrupt, missing, duplicate, unsupported, out-of-bounds and symlink rejection; originals preserved")

        for value in ["password=fixture", "/private/tmp/fixture", "file:///example", #"{"api_key":"fixture"}"#] {
            let sensitive = try ResearchRun(goal: value, acceptance: run.acceptance, sources: run.sources, model: "fixture", budget: 3)
            let redacted = try Archive.prepare(sensitive)
            precondition(redacted.state.title != value && redacted.files.count == 2)
        }
        let ref = ReaderKnowledgeReference(base: UUID(), entry: .init(id: UUID(), member: .note(UUID())),
                                           revision: "1", unit: 0, passage: 6, start: 0, label: "note")
        var linked = try ResearchRun(goal: "linked", acceptance: "extract", sources: [.init(title: "hidden", text: "hidden", reference: ref)],
                                     model: "fixture", budget: 3)
        try linked.apply(.start)
        try linked.apply(.finish(linked.attempt!.id, #"{"action":"source.fetch","quote":"hidden"}"#, 7, false))
        let shared = try Archive.prepare(linked, shareLocators: true, includeTrace: true)
        let location = try shared.exportWorkspace(to: root)
        let imported = try Archive.load(location)
        precondition(location.deletingLastPathComponent().lastPathComponent == ".agent_workspace")
        precondition(imported.state.locators?.first?.reference == ref && !imported.verified)
        precondition(imported.files["events.jsonl"] != nil && !imported.files.values.contains { String(decoding: $0, as: UTF8.self).contains("hidden") })
        print("PASS opt-in locator and trace export without restricted text")
        let stripped = try Archive.prepare(linked)
        precondition(stripped.files.count == 2 && !stripped.files.values.contains { String(decoding: $0, as: UTF8.self).contains("hidden") })
        print("PASS credential, knowledge source and path omission")
    }
}
