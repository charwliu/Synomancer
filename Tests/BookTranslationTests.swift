import Foundation

@main
struct BookTranslationTests {
    @MainActor static func rejects(_ action: () async throws -> Void) async throws {
        do { try await action(); fatalError("Accepted stale operation") } catch is TranslationFailure {}
    }

    // A short row header ("East") used to return ID 1 even when its ID was 4.
    static func checkCells(_ store: BookTranslationStore, root: URL, model: String, cache: String) async throws {
        let config = BookTranslation.Configuration(book: "table", generation: 1, revision: "fixture", model: model,
            glossary: "Region=地区\nSeason=季节", template: "tables-v4")
        let grid = [
            ("Region", 0, 0, 2, 1), ("Season", 0, 1, 1, 2),
            ("Spring", 1, 1, 1, 1), ("Autumn", 1, 2, 1, 1),
            ("East", 2, 0, 2, 1), ("Rain", 2, 1, 1, 1), ("Cloud", 2, 2, 1, 1),
            ("Merged", 3, 1, 1, 2)
        ]
        var cells = [BookTranslation.Block]()
        for (id, item) in grid.enumerated() {
            let cell = BookTranslation.Structure.Cell(position: id, columns: 3, count: grid.count,
                placement: .init(row: item.1, column: item.2, rowSpan: item.3, columnSpan: item.4,
                                 header: id <= 4, rows: 4, headerRows: 2))
            cells.append(.init(id: id, unit: 0, source: item.0, structure: .init(kind: .tableCell, offset: id * 10, cell: cell)))
        }
        let job = try await store.start(config: config, title: "合并表格", blocks: cells, action: UUID())
        var running = try await store.begin(job)
        for block in cells {
            if block.id == 4 {
                let snapshot = running
                try await rejects {
                    _ = try await store.commit(snapshot, blockID: 1, output: "错误编号", truncated: false)
                }
            }
            let answer = try await BookTranslationModel.translate(block, config: config, cache: .init(path: cache, bookmark: nil))
            running = try await store.commit(running, blockID: block.id, output: answer.text, truncated: answer.truncated)
        }
        let draft = try await store.draft(running)
        precondition(draft.map(\.digest) == cells.map(\.digest))
        let folder = try BookTranslationExport.publish(running, blocks: draft, parent: root)
        let tex = try String(contentsOf: folder.appending(path: "unit-1.tex"), encoding: .utf8)
        precondition(tex.contains("rowhead=2") && tex.contains("r=2,c=1") && tex.contains("r=1,c=2"))
        print("PASS real table cell translations, rejected stale program ID, spans and export", draft.map(\.draftText))
    }

    static func checkChapters(root: URL) async throws {
        let store = try BookTranslationStore(url: root.appending(path: "chapters.sqlite"))
        let config = BookTranslation.Configuration(book: "chapters", generation: 1, revision: "rev", model: "fixture", glossary: "")
        let rows: [BookTranslation.Block] = [
            .init(id: 0, unit: 0, source: "First"),
            .init(id: 1, unit: 1, source: "", structure: .init(kind: .figure, offset: 0)),
            .init(id: 2, unit: 2, source: "Second", structure: .init(kind: .paragraph, offset: 5)),
            .init(id: 3, unit: 2, source: "Last", structure: .init(kind: .heading, offset: 20))
        ]
        let catalog = BookTranslation.Catalog(units: 3, starts: [.init(unit: 0, offset: 0), .init(unit: 2, offset: 20)])
        let job = try await store.start(config: config, title: "章节", blocks: rows, action: UUID())
        let running = try await store.begin(job)
        let chapter = try await store.nextChapter(running, catalog: catalog)
        precondition(chapter.map(\.id) == [0, 1, 2])
        let fallback = try await store.nextChapter(running, catalog: .init(units: 3))
        precondition(fallback.count == 1)
        let direct = try await BookTranslationModel.translateChapter(chapter, glossary: "") { messages in
            precondition(messages.last!.content.contains("First") && messages.last!.content.contains("Second"))
            return ("第一段\n\n第二段", false)
        }
        precondition(direct == ["第一段", "", "第二段"])
        for truncated in [true, false] {
            let retry = try await BookTranslationModel.translateChapter(chapter, glossary: "") { messages in
                let input = messages.last!.content
                if input.contains("First") && input.contains("Second") {
                    return (truncated ? "残缺\n译文" : "合并", truncated)
                }
                return (input.contains("First") ? "第一段" : "第二段", false)
            }
            precondition(retry == direct)
        }
        try await rejects { _ = try await store.commitChapter(running, rows: chapter, outputs: ["第一段"]) }
        try await rejects { _ = try await store.commitChapter(running, rows: chapter, outputs: direct + ["越界"]) }
        try await rejects {
            _ = try await store.commitChapter(running, rows: [chapter[0], chapter[2], chapter[1]], outputs: direct)
        }
        try await rejects { _ = try await store.commitChapter(running, rows: chapter, outputs: ["第一段", "", " "]) }
        let empty = try await store.translatedRows(running, from: 0)
        precondition(empty.isEmpty)
        let saved = try await store.commitChapter(running, rows: chapter, outputs: direct)
        precondition(saved.completed == 3 && saved.phase == .running)
        let paused = try await store.stop(saved)
        let preview = try await store.translatedRows(paused, from: 0)
        precondition(preview.map(\.translation) == ["第一段", nil, "第二段"])
        let resumed = try await store.begin(paused)
        let rest = try await store.nextChapter(resumed, catalog: catalog)
        try await rejects { _ = try await store.commitChapter(saved, rows: rest, outputs: ["过期"]) }
        precondition(rest.map(\.id) == [3])
        let done = try await store.commitChapter(resumed, rows: rest, outputs: ["末段"])
        let delta = try await store.translatedRows(done, from: preview.count)
        precondition(delta.map(\.translation) == ["末段"] && done.phase == .draft)
        let plan = try await store.revisionPlan(parent: done.id, count: 4, terms: "First=首段\nLast=尾段",
            blocks: rows, edits: [3: "人工末段"])
        precondition(plan.affected == [0, 3] && plan.protected == [3])
        let subset = try await BookTranslationModel.translateChapter(rows, glossary: "First=首段\nLast=尾段", plan: plan) {
            precondition($0.last!.content.contains("First"))
            return ("首段", false)
        }
        precondition(subset == ["首段", "", "第二段", "人工末段"])
        var alternate = config
        alternate.plan = .init(folder: "/fixture", pdf: true, proofService: nil, endpoint: nil, wholeBook: false)
        let separate = try await store.start(config: alternate, title: "章节", blocks: rows, action: UUID(), bookmark: Data([1]))
        precondition(separate.id != done.id)
        var distinct: Set<UUID> = [done.id, separate.id]
        for (folder, pdf, whole, spaced) in [("/one", true, true, true), ("/two", true, true, true),
                                              ("/two", false, true, true), ("/two", false, false, true),
                                              ("/two", false, false, false)] {
            alternate.spacious = spaced ? true : nil
            alternate.plan = .init(folder: folder, pdf: pdf, proofService: "fixture",
                                   endpoint: URL(string: "https://fixture.invalid/v1"), wholeBook: whole)
            let first = try await store.start(config: alternate, title: "版本", blocks: rows, action: UUID(), bookmark: Data([1]))
            let repeated = try await store.start(config: alternate, title: "版本", blocks: rows, action: UUID(), bookmark: Data([2]))
            let renewed = try await store.access(first.id)
            precondition(distinct.insert(first.id).inserted && first.id == repeated.id && renewed == Data([2]))
        }
        let adjacent = try await store.revisionPlan(parent: done.id, count: 4, terms: "Second=次段", blocks: rows, edits: [:])
        let updated = try await BookTranslationModel.translateChapter(rows, glossary: "Second=次段", plan: adjacent) {
            precondition($0.last!.content.contains("Last") && $0.last!.content.contains("相邻原文"))
            return ("次段", false)
        }
        precondition(updated == ["第一段", "", "次段", "末段"])
        let persisted = try BookTranslationStore(url: root.appending(path: "chapters.sqlite"))
        let rebuilt = try await persisted.revisionPlan(parent: done.id, count: 4, terms: "Second=次段", blocks: rows, edits: [:])
        let drifted = try await persisted.revisionPlan(parent: done.id, count: 4, terms: "Second=次段",
                                                      blocks: rows, edits: [0: "改写"])
        precondition(adjacent.fork == rebuilt.fork && rebuilt.fork != drifted.fork)
        print("PASS distinct folder, PDF, proof scope, template, bookmark renewal, context and changed parent digest")
        try await store.milestone(done.id, .init(message: "待编译"))
        try await store.milestone(done.id, .init(message: "待编译"))
        let reopened = try BookTranslationStore(url: root.appending(path: "chapters.sqlite"))
        let events = try await reopened.steps(done.id, after: 0)
        precondition(events.count == 1)
        try await store.milestone(done.id, .init(message: "完成", pdf: "hash"))
        let deltaEvents = try await reopened.steps(done.id, after: events[0].0)
        precondition(deltaEvents.count == 1 && deltaEvents.first?.1.pdf == "hash")
        print("PASS delivery identity, restart, event cursor, selective retranslation and protected edit")
        print("PASS cross-file chapters, anchor boundaries, split recovery, atomic save, live draft and resume")
    }

    static func main() async throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[1])
        let db = root.appending(path: "test.sqlite")
        let one = try BookTranslationStore(url: db)
        let two = try BookTranslationStore(url: db)
        let config = BookTranslation.Configuration(book: "fixture", generation: 1, revision: "rev1",
                                                    model: args.count > 3 ? args[3] : "fixture", glossary: "trial = 试验")
        let source = try BookTranslation.Block.split([["The trial lasted 12 days.", "The result was 5%."], [], ["CLICK HERE TO SIGN UP"]])
        precondition(source.count == 4 && source[2].issue != nil)
        let longTranslation = String(repeating: "译", count: BookTranslation.maxTranslationBytes / 3)
        let acceptedLong = try source[0].accepting(longTranslation, truncated: false)
        precondition(acceptedLong.translation == longTranslation)
        let long = String(repeating: "汉字abc", count: 450)
        let segments = try BookTranslation.Block.split([[long]])
        precondition(segments.map(\.source).joined() == long && segments.allSatisfy { $0.source.count <= 700 })
        if args.count == 3, args[2] == "--interrupt" || args[2] == "--recover" {
            let action = UUID(uuidString: "D09A6AB7-C572-43FA-8D74-DB116102F567")!
            if args[2] == "--interrupt" {
                let job = try await one.start(config: config, title: "进度", blocks: source, action: action)
                let running = try await one.begin(job)
                _ = try await one.commit(running, blockID: 0, output: "试验持续 12 天。", truncated: false)
            } else {
                let restored = try await one.history()
                let replayed = try await one.start(config: config, title: "进度", blocks: source, action: action)
                precondition(restored.count == 1 && restored[0].id == replayed.id && replayed.phase == .paused)
                let resumed = try await one.begin(replayed)
                let block = try await one.next(resumed)
                precondition(block.id == 1 && resumed.completed == 1)
                print("PASS cross-process recovery resumes at first pending block with stable action mapping")
            }
            return
        }
        try await checkChapters(root: root)
        let action = UUID(), subscription = UUID()
        let stopped = UUID()
        try await one.detach(stopped)
        try await rejects { _ = try await two.start(config: config, title: "书", blocks: source, action: UUID(), subscriber: stopped) }
        async let library = one.start(config: config, title: "试验 & 观察", blocks: source, action: UUID())
        async let agent = two.start(config: config, title: "试验 & 观察", blocks: source, action: action, subscriber: subscription)
        let (a, b) = try await (library, agent)
        let replay = try await one.start(config: config, title: "书", blocks: source, action: action, subscriber: subscription)
        precondition(a.id == b.id && b.id == replay.id)
        let started = try await one.begin(a)
        try await rejects { _ = try await two.begin(b) }
        let events = try await two.events(a.id, subscriber: subscription, after: -1)
        precondition(events.map(\.revision) == [0,1])
        try await two.detach(subscription)
        let detached = try await one.events(a.id, subscriber: subscription, after: 0)
        precondition(detached.isEmpty)
        print("PASS concurrent launch, action replay, single execution, event replay and detach isolation")
        if args.count > 3 {
            var job = started
            while job.phase == .running {
                let block = try await one.next(job)
                let answer = try await BookTranslationModel.translate(block, config: config,
                    cache: .init(path: args[2], bookmark: nil))
                FileHandle.standardError.write(Data((String(describing: answer) + "\n").utf8))
                job = try await one.commit(job, blockID: block.id, output: answer.text, truncated: answer.truncated)
            }
            let rows = try await one.draft(job)
            precondition(rows.count == 4 && rows[0].translation?.contains("12") == true && rows[1].translation?.contains("5") == true)
            let fourth = rows[3]
            precondition(fourth.id == 3 && fourth.translation?.contains("注册") == true &&
                         !fourth.draftText.contains("\"translation\"") && !fourth.draftText.contains("```"))
            print("PASS real plain translation of short signup label at program ID 3")
            let receiver = try BookTranslationStore(url: root.appending(path: "receiver.sqlite"))
            let request = BookTranslation.Configuration(book: config.book, generation: config.generation,
                revision: config.revision, model: TranslationTransfer.receiver, glossary: config.glossary)
            let local = try await receiver.start(config: request, title: "试验", blocks: source, action: UUID())
            let file = try await one.transfer(job).write(to: root)
            let copy = try await receiver.receive(TranslationTransfer.read(file), for: local)
            let recovered = try await receiver.draft(copy)
            precondition(rows.map(\.translation) == recovered.map(\.translation) && copy.issues == job.issues)
            _ = try BookTranslationExport.publish(copy, blocks: recovered, parent: root)
            print("PASS real KernStride local draft, offline transfer and TeX export", job.completed, job.issues)
            try await checkCells(one, root: root, model: config.model, cache: args[2])
            return
        }
        let first = "试验持续 12 天。"
        for reply in ["", "  \n\t", longTranslation + "a", first] {
            try await rejects { _ = try await one.commit(started, blockID: 0, output: reply, truncated: reply == first) }
        }
        try await rejects { _ = try await one.commit(started, blockID: 1, output: "错段", truncated: false) }
        let short = source[3]
        let otherID = BookTranslation.Block(id: 77, unit: short.unit, source: short.source)
        let messages = try BookTranslationModel.messages(for: short, glossary: "")
        let otherMessages = try BookTranslationModel.messages(for: otherID, glossary: "")
        precondition(messages.map(\.content) == otherMessages.map(\.content))
        let accepted = try short.accepting("点击此处注册", truncated: false)
        precondition(accepted.id == 3 && accepted.translation == "点击此处注册" && accepted.source == short.source)
        print("PASS identical prompts across program IDs and plain short-text translation")
        let partial = try await one.commit(started, blockID: 0, output: first, truncated: false)
        let cancelled = try await two.stop(started, cancel: true)
        let resumed = try await one.begin(cancelled)
        try await rejects { _ = try await two.stop(started, cancel: true) }
        try await rejects { _ = try await two.commit(partial, blockID: 1, output: "旧", truncated: false) }
        precondition(resumed.execution != started.execution && resumed.completed == 1)
        let restarted = try BookTranslationStore(url: db, process: UUID())
        let history = try await restarted.history()
        precondition(history.count == 1 && history[0].phase == .paused && history[0].completed == 1)
        let next = try await restarted.begin(history[0])
        let second = try await restarted.commit(next, blockID: 1, output: "结果为 6%。", truncated: false)
        let third = try await restarted.commit(second, blockID: 2, output: "", truncated: false)
        let draft = try await restarted.commit(third, blockID: 3, output: #"摘要 \input{bad} % # & ~ ^ _ $"#, truncated: false)
        let blocks = try await restarted.draft(draft)
        precondition(draft.phase == .draft && draft.issues == 2 && blocks.first?.translation == "试验持续 12 天。")
        print("PASS truncated, empty, oversized and wrong program ID rejection, restart, late reply, numeric drift, missing page")
        let folder = try BookTranslationExport.publish(draft, blocks: blocks, parent: root)
        let other = try BookTranslationExport.publish(draft, blocks: blocks, parent: root)
        let last = try String(contentsOf: folder.appending(path: "unit-3.tex"), encoding: .utf8)
        precondition(folder != other && !last.contains(#"\input{bad}"#) && last.contains(#"\textbackslash{}"#))
        print("PASS TeX escaping and distinct publication directories")
        if args.count == 3 { _ = try BookTranslationExport.publish(draft, blocks: blocks, parent: URL(fileURLWithPath: args[2])) }
    }
}
