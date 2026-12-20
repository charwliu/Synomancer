import Foundation

@main
struct TranslationWorkspaceTests {
    typealias Job = BookTranslation

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("db")
        let store = try BookTranslationStore(url: url)
        let config = Job.Configuration(book: "fixture", generation: 1, revision: "test", model: "local", glossary: "A=B\n")
        let rows = try Job.Block.split([["First\n<!-- block:3 -->", "Second"], ["Third"]])
        var job = try await store.start(config: config, title: "../Test", blocks: rows, action: UUID())
        job = try await store.begin(job)
        job = try await store.commit(job, blockID: 0, output: "一\n<!-- block:8 -->", truncated: false)
        do { _ = try await store.migrate(to: root, bookmark: nil, catalogs: [:]); fatalError() } catch is TranslationFailure {}
        job = try await store.stop(job)
        let count = try await store.migrate(to: root, bookmark: nil, catalogs: [:])
        let reopened = try BookTranslationStore(url: url)
        let repeated = try await reopened.migrate(to: root, bookmark: nil, catalogs: [:])
        precondition(count == 1 && repeated == 0)
        let folder = root.appendingPathComponent("-Test")
        let file = folder.appendingPathComponent("translated/00-Chapter 0.md")
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacingOccurrences(of: "一", with: "手改").write(to: file, atomically: true, encoding: .utf8)
        job = try await reopened.begin(job)
        job = try await reopened.commit(job, blockID: 1, output: "二", truncated: false)
        let other = folder.appendingPathComponent("translated/01-Chapter 1.md")
        try Data("外部文件".utf8).write(to: other)
        do { _ = try await reopened.commit(job, blockID: 2, output: "三", truncated: false); fatalError() } catch is TranslationFailure {}
        let protected = try String(contentsOf: other, encoding: .utf8)
        precondition(protected == "外部文件")
        try fm.removeItem(at: other)
        job = try await reopened.commit(job, blockID: 2, output: "三", truncated: false)
        let draft = try await reopened.draft(job)
        precondition(draft[0].translation == "手改\n<!-- block:8 -->" && draft[2].translation == "三")
        let branch = try await reopened.revisionPlan(parent: job.id, count: job.completed, terms: "First=首段\nSecond=次段",
                                                     blocks: rows, edits: [:])
        precondition(branch.protected == [0] && branch.affected == [0, 1])
        precondition(branch.reuse[0] == draft[0].translation && branch.reuse[1] == nil && branch.reuse[2] == "三")
        print("PASS external Markdown edits survive glossary change and restart")
        let db = try AgentRunDatabase(url: url)
        let workspace = TranslationWorkspace(db: db, job: job)
        try db.transaction { try workspace.review(0, previous: nil, text: "校对一") }
        _ = try await reopened.draft(job)
        let reviewed = folder.appendingPathComponent("reviewed/00-Chapter 0.md")
        let proof = try String(contentsOf: reviewed, encoding: .utf8)
        precondition(proof.contains("校对一"))
        let catalogForTest = Job.Catalog(units: 2)
        let sourceDir = folder.appendingPathComponent("original")
        let sourceFile = sourceDir.appendingPathComponent("00-Chapter 0.md")
        let savedSource = try Data(contentsOf: sourceFile)
        let savedTranslation = try Data(contentsOf: file)
        let savedProof = try Data(contentsOf: reviewed)
        try Data("外部修改".utf8).write(to: sourceFile)
        _ = try await reopened.reextract(job, blocks: rows, catalog: catalogForTest, template: config.template, action: UUID())
        let backupFolder = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("original-backup-") }!
        let external = try Data(contentsOf: backupFolder.appendingPathComponent(sourceFile.lastPathComponent))
        let rebuilt = try Data(contentsOf: sourceFile)
        precondition(external == Data("外部修改".utf8) && rebuilt == savedSource)
        try fm.removeItem(at: sourceDir)
        _ = try await reopened.reextract(job, blocks: rows, catalog: catalogForTest, template: config.template, action: UUID())
        let afterRestore = try await reopened.draft(job)
        let translationAfter = try Data(contentsOf: file)
        let proofAfter = try Data(contentsOf: reviewed)
        precondition(afterRestore[0].translation == draft[0].translation && translationAfter == savedTranslation && proofAfter == savedProof)
        print("PASS missing original directory, backup of external edits, untouched translation and proof")
        try Data("损坏".utf8).write(to: file)
        do { _ = try await reopened.transfer(job); fatalError() } catch is TranslationFailure {}
        let backup = try db.read("SELECT block FROM translation_backup ORDER BY n", []) {
            try JSONDecoder().decode(Job.Block.self, from: $0.blob(0)!)
        }
        precondition(backup.count == 3 && backup[0].translation == "一\n<!-- block:8 -->")
        let indexed = try db.read("SELECT block FROM translation_blocks", []) {
            try JSONDecoder().decode(Job.Block.self, from: $0.blob(0)!)
        }
        precondition(indexed.allSatisfy { $0.source.isEmpty && $0.translation == nil && $0.structure?.png == nil })

        let variant = Job.Configuration(book: "other", generation: 1, revision: "test", model: "local", glossary: "")
        let duplicate = try await reopened.start(config: variant, title: "../Test", blocks: rows, action: UUID())
        let otherFolder = root.appendingPathComponent("-Test - " + duplicate.id.uuidString)
        let first = otherFolder.appendingPathComponent("original/00-Chapter 0.md")
        let saved = try Data(contentsOf: first)
        let target = root.appendingPathComponent("outside.md")
        try saved.write(to: target)
        try fm.removeItem(at: first)
        try fm.createSymbolicLink(at: first, withDestinationURL: target)
        let active = try await reopened.begin(duplicate)
        do { _ = try await reopened.next(active); fatalError() } catch is TranslationFailure {}
        try fm.removeItem(at: first)
        try saved.write(to: first)
        let restored = try await reopened.next(active)
        precondition(restored.source == rows[0].source)
        do {
            _ = try await reopened.reextract(active, blocks: rows, catalog: catalogForTest, template: variant.template, action: UUID())
            fatalError("Running job replaced")
        } catch is TranslationFailure {}
        let stopped = try await reopened.stop(active)
        let merged = try Job.Block.split([["First and second"], ["Third"]])
        let action = UUID()
        for _ in 0..<2 {
            _ = try await reopened.reextract(stopped, blocks: merged, catalog: catalogForTest, template: "epub-v5", action: action)
        }
        let history = try await reopened.history()
        precondition(history.count == 3 && history[0].total == 2 && history[0].completed == 0 && history[0].phase == .paused)
        let unchanged = try Data(contentsOf: first)
        precondition(unchanged == saved)
        print("PASS reject running replacement and preserve prior extraction when paragraphs change")
        let replacement = root.appendingPathComponent("relocated", isDirectory: true)
        try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
        let copy: @Sendable (URL, URL) throws -> Void = { source, destination in
            try FileManager.default.copyItem(at: source, to: destination)
        }
        let running = try await reopened.begin(history[0])
        do {
            _ = try await reopened.migrate(to: replacement, bookmark: nil, catalogs: [:], copyExisting: copy)
            fatalError("Relocated an active translation")
        } catch is TranslationFailure {}
        _ = try await reopened.stop(running)
        let conflict = replacement.appendingPathComponent(otherFolder.lastPathComponent)
        try fm.createDirectory(at: conflict, withIntermediateDirectories: false)
        do {
            _ = try await reopened.migrate(to: replacement, bookmark: nil, catalogs: [:], copyExisting: copy)
            fatalError("Overwrote an existing translation folder")
        } catch is CocoaError {}
        let originalWorkspace = try await reopened.workspace()
        precondition(originalWorkspace?.path == root.path)
        let rejected = root.appendingPathComponent("rejected", isDirectory: true)
        try fm.createDirectory(at: rejected, withIntermediateDirectories: false)
        var finalized = false
        do {
            _ = try BookTranslationStore.migrate(in: db, to: rejected, bookmark: nil, catalogs: [:], copyExisting: copy) {
                finalized = true
                throw TranslationFailure("Fixture: library directory update failed")
            }
            fatalError("Published the translation directory after a failed library update")
        } catch is TranslationFailure {}
        let rolledBackWorkspace = try await reopened.workspace()
        precondition(finalized && rolledBackWorkspace?.path == root.path)
        try fm.removeItem(at: replacement)
        try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
        _ = try await reopened.migrate(to: replacement, bookmark: nil, catalogs: [:], copyExisting: copy)
        let relocatedWorkspace = try await reopened.workspace()
        precondition(relocatedWorkspace?.path == replacement.path)
        let relocatedFirst = replacement.appendingPathComponent(otherFolder.lastPathComponent)
            .appendingPathComponent("original/00-Chapter 0.md")
        let relocatedBytes = try Data(contentsOf: relocatedFirst)
        let preservedBytes = try Data(contentsOf: first)
        precondition(relocatedBytes == saved && preservedBytes == saved)
        print("PASS translation relocation preserved source files and refused active jobs and destination conflicts")
        print("PASS separate legacy backup, metadata-only active index, duplicate titles, symlink refusal and new jobs")
        print("PASS migration, restart, partial chapter, external edits, collision, journal replay and broken marker")
        var illustrated = try Job.Block.split([["One", "Two"], ["Three"], ["Four"]])
        let image = Data([1, 2, 3])
        for id in [0, 3] {
            illustrated[id].structure = Job.Structure(kind: .paragraph, offset: id, png: image)
        }
        let sample = Job.Configuration(book: "shared", generation: 1, revision: "A", model: "local", glossary: "")
        var batch = try await reopened.start(config: sample, title: "Shared", blocks: illustrated, action: UUID())
        batch = try await reopened.begin(batch)
        batch = try await reopened.commit(batch, blockID: 0, output: "一", truncated: false)
        batch = try await reopened.commitChapter(batch, rows: Array(illustrated.dropFirst()), outputs: ["二", "三", "四"])
        let shared = TranslationWorkspace(db: db, job: batch)
        let result = try shared.read(0..<4)
        precondition(result.compactMap(\.translation) == ["一", "二", "三", "四"])
        precondition(result.compactMap { $0.structure?.png } == [image, image])
        for id in [0, 1, 3] {
            try db.transaction { try shared.review(id, previous: nil, text: "edit-\(id)") }
        }
        let sparse = try shared.reviewed(ids: [3, 0])
        precondition(sparse == [0: "edit-0", 3: "edit-3"])
        let assets = replacement.appendingPathComponent("Shared/assets")
        let images = try fm.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
        precondition(images.count == 1)
        try Data([4]).write(to: images[0])
        do { _ = try shared.read(3..<4); fatalError("Reused stale image") } catch is TranslationFailure {}
        print("PASS cross-chapter batches, sparse reviews and shared image revalidation")
        guard CommandLine.arguments.count >= 2 else { return }
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        func read<T: Decodable>(_ file: String) throws -> T {
            try JSONDecoder().decode(T.self, from: Data(contentsOf: fixture.appendingPathComponent(file + ".json")))
        }
        let updated = fm.fileExists(atPath: fixture.appendingPathComponent("final.json").path)
        let blocks: [Job.Block] = try read(updated ? "final" : "chapter")
        let starts: [[Int]] = try read(updated ? "newtoc" : "toc")
        let outputs: [String] = try read(updated ? "translated9" : "translations")
        let catalog = Job.Catalog(units: 39, starts: starts.map { .init(unit: $0[0], offset: $0[1]) })
        let heading = blocks.first { $0.source.hasPrefix("CHAPTER 9 ") }!
        let chapter = blocks.filter { catalog.chapter(of: $0) == catalog.chapter(of: heading) }
        let end = chapter.last!.id + 1
        precondition(chapter.first?.id == heading.id && outputs.count == chapter.count)
        if updated {
            let old: [Job.Block] = try read("chapter")
            let input: [Job.Block] = try read("merged9")
            precondition(input.map(\.source) == chapter.map(\.source))
            precondition(old.map(\.source).joined() == blocks.map(\.source).joined())
            precondition(blocks.count == 2041 && chapter.count == 97)
        } else {
            precondition(heading.id == 812 && end == 922 && outputs.count == 110)
        }
        let realURL = root.appendingPathComponent("real")
        let old = try BookTranslationStore(url: realURL)
        var book = try await old.start(config: config, title: "Where the Money Is", blocks: blocks, action: UUID())
        book = try await old.begin(book)
        // Synthetic prefix only. Real model output starts with the ninth chapter.
        for offset in stride(from: 0, to: heading.id, by: 128) {
            let batch = Array(blocks[offset..<min(offset + 128, heading.id)])
            book = try await old.commitChapter(book, rows: batch, outputs: batch.map { $0.source.isEmpty ? "" : "Fixture" })
        }
        book = try await old.commitChapter(book, rows: chapter, outputs: outputs)
        book = try await old.stop(book)
        let before = try await old.translatedRows(book, from: 0)
        _ = try await old.migrate(to: root, bookmark: nil, catalogs: [book.id: catalog])
        let new = try BookTranslationStore(url: realURL)
        let after = try await new.translatedRows(book, from: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let lhs = try encoder.encode(before), rhs = try encoder.encode(after)
        precondition(lhs == rhs && after[heading.id + 37].translation == outputs[37])
        let original = root.appendingPathComponent("Where the Money Is/original")
        let files = try fm.contentsOfDirectory(atPath: original.path)
        try fm.removeItem(at: original)
        _ = try await new.reextract(book, blocks: blocks, catalog: catalog, template: "epub-v5", action: UUID())
        let restoredBook = try await new.translatedRows(book, from: 0)
        let restoredData = try encoder.encode(restoredBook)
        let restoredFiles = try fm.contentsOfDirectory(atPath: original.path)
        precondition(restoredData == lhs && Set(restoredFiles) == Set(files))
        if !updated, CommandLine.arguments.count > 2 {
            let latest = URL(fileURLWithPath: CommandLine.arguments[2])
            let fresh = try JSONDecoder().decode([Job.Block].self, from: Data(contentsOf: latest))
            _ = try await new.reextract(book, blocks: fresh, catalog: catalog, template: "epub-v5", action: UUID())
            let jobs = try await new.history()
            precondition(jobs.count == 2 && jobs[0].total == 2041 && jobs[0].completed == 0 && jobs[1].id == book.id)
            let untouched = try await new.translatedRows(book, from: 0)
            let oldData = try encoder.encode(untouched)
            precondition(oldData == lhs)
            print("PASS Where the Money Is 2195 to 2041, original progress and draft preserved")
        }
        let newJob = try await new.begin(book)
        let next = try await new.nextChapter(newJob, catalog: catalog)
        precondition(next.first?.id == end)
        print("PASS Where the Money Is", blocks.count, "blocks", files.count, "files, exact chapter 9, resume at", end + 1)
    }
}
