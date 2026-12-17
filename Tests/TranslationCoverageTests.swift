import Foundation

@main
struct TranslationCoverageTests {
    private static func rejects<T>(_ body: () throws -> T) throws {
        do { _ = try body(); fatalError("Invalid draft accepted") }
        catch is TranslationFailure {}
    }

    static func main() async throws {
        typealias Block = BookTranslation.Block
        let config = BookTranslation.Configuration(book: "synthetic", generation: 1, revision: "fixture",
            model: "local", glossary: "Trial = 试验\nAI=人工智能\nAI=人工智能\n书=书籍\nword=词\nWord=字\n自由备注")
        let blocks: [Block] = [
            .init(id: 0, unit: 0, source: "Trial of a new idea.", translation: "关于这个想法的试验。"),
            .init(id: 1, unit: 0, source: "TRIAL  of a new idea.", translation: "这次测试有不同译法。"),
            .init(id: 2, unit: 0, source: "Different source.", translation: "关于这个想法的试验。"),
            .init(id: 3, unit: 1, source: "AI书", translation: "人工智能的书"),
            .init(id: 4, unit: 1, source: "", issue: "底本缺页"),
            .init(id: 5, unit: 1, source: "", structure: .init(kind: .equation, offset: 11, formula: .atom("x"))),
            .init(id: 6, unit: 1, source: "", issue: "图片缺失", structure: .init(kind: .figure, offset: 15)),
            .init(id: 7, unit: 1, source: "Tiny", translation: "短"),
            .init(id: 8, unit: 1, source: "Tiny", translation: "短", issue: "数字变化")
        ]
        let kinds: [BookTranslation.Structure.Kind] = [.caption, .listItem, .note, .note]
        let complex = kinds.enumerated().map { i, kind in
            Block(id: i, unit: 0, source: "A", translation: "甲", structure: .init(kind: kind, offset: i))
        }
        var layout = config
        layout.spacious = true
        let test = BookTranslation(id: UUID(), config: layout, title: "结构", total: complex.count,
                                   completed: complex.count, phase: .draft)
        let check = try BookTranslationCoverage(job: test, blocks: complex)
        precondition(Set(check.findings.keys) == [0, 1, 3])
        let files = try BookTranslationExport.prepare(test, blocks: complex, edition: "校对稿").files
        precondition(String(decoding: files["main.tex"]!, as: UTF8.self).contains("\\linespread{1.45}"))
        precondition(String(decoding: files["review.txt"]!, as: UTF8.self).contains("待核对"))
        print("PASS complex captions, list depth, consecutive notes and spacious template")
        let tally = BookTranslation.Catalog(units: 2, entries: 2, unresolved: ["目录引用失效"])
        let job = BookTranslation(id: UUID(), config: config, title: "合成核对", total: blocks.count,
            completed: blocks.count, phase: .draft, sourceHash: try TranslationTransfer.hash(blocks))
        let result = try BookTranslationCoverage(job: job, blocks: blocks, catalog: tally)
        precondition(result.translated == 6 && result.fixed == 1 && result.missing == 2 && result.verified)
        precondition(result.notices.count == 3 && result.terms == 3 && result.findings.count == 6)
        precondition(result.findings[0] == nil && result.findings[7] == nil)
        precondition(result.findings[1]?.map(\.category) == [.repeated, .terminology])
        precondition(result.findings[2]?.first?.category == .repeated)
        precondition(result.findings[3]?.first?.reason.contains("书籍") == true)
        precondition(result.findings[4]?.count == 1 && result.findings[6]?.count == 1)
        precondition(result.findings[8]?.first?.category == .review)
        print("PASS independent counts, duplicate source and translation, glossary boundaries, conflict and missing assets")

        var legacy = job
        legacy.sourceHash = nil
        let old = try BookTranslationCoverage(job: legacy, blocks: blocks, catalog: tally)
        precondition(!old.verified && old.statuses == result.statuses)
        try rejects { try BookTranslationCoverage(job: job, blocks: blocks, catalog: .init(units: 3)) }
        try rejects { try BookTranslationCoverage(job: job, blocks: Array(blocks.dropLast())) }
        var changed = blocks
        changed[2] = blocks[1]
        try rejects { try BookTranslationCoverage(job: legacy, blocks: changed) }
        changed[2] = .init(id: 2, unit: 2, source: "Wrong unit", translation: "跳章")
        try rejects { try BookTranslationCoverage(job: legacy, blocks: changed) }
        changed[2] = .init(id: 2, unit: 0, source: "Modified source", translation: "换底本")
        try rejects { try BookTranslationCoverage(job: job, blocks: changed) }
        changed = blocks
        changed[3].translation = "  "
        let blank = try BookTranslationCoverage(job: job, blocks: changed)
        precondition(blank.missing == 3 && blank.statuses[3] == "缺少译文")
        changed[3].translation = "人工智能书籍"
        let revised = try BookTranslationCoverage(job: job, blocks: changed)
        precondition(revised.findings[3] == nil && result.findings[3] != nil)
        print("PASS legacy read, chapter and ID gaps, mismatched source, empty translation and independent edit")

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try BookTranslationExport.publish(job, blocks: blocks, parent: root,
                                                       edition: "校对稿", catalog: tally)
        let prepared = try BookTranslationExport.prepare(job, blocks: blocks)
        let kind = BookPublication.Kind.project(job.id)
        let provider = BookVersionFixture()
        let target = root.appending(path: "Translation-fixture")
        let unsupported = try await BookPublication.Preview.load(target, kind: kind, provider: nil)
        precondition(unsupported == nil)
        let preview = try await BookPublication.Preview.load(target, kind: kind, provider: provider)!
        provider.editElsewhere()
        do {
            _ = try await prepared.replace(in: root, approval: preview.confirmReplacement())
            fatalError("Remote edit lost")
        } catch BookPublication.Failure.conflict {}
        let approval = try await BookPublication.Preview.load(target, kind: kind, provider: provider)!.confirmReplacement()
        do {
            _ = try await prepared.replace(in: folder, approval: approval)
            fatalError("Target redirected")
        } catch BookPublication.Failure.conflict {}
        let foreignTarget = URL(string: "https://fixture.invalid" + target.path)!
        let foreignApproval = try await BookPublication.Preview.load(foreignTarget, kind: kind, provider: provider)!.confirmReplacement()
        do {
            _ = try await prepared.replace(in: root, approval: foreignApproval)
            fatalError("Accepted same path on another provider")
        } catch BookPublication.Failure.conflict {}
        precondition(provider.saved == nil)
        let replacement = try await prepared.replace(in: root, approval: approval)
        precondition(replacement == target && provider.saved?.files["unit-2.tex"] != nil)
        let package = provider.saved!
        do {
            _ = try package.publish(in: root, id: UUID()) {
                let stage = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.hasPrefix(".publish-") }!
                try Data("foreign".utf8).write(to: stage.appending(path: "unit-1.tex"))
            }
            fatalError("Altered chapter published")
        } catch BookPublication.Failure.incomplete {}
        let fm = FileManager.default
        let moved = root.appending(path: "moved")
        var replacementFolder: URL?
        do {
            _ = try package.publish(in: root, id: UUID()) {
                let stage = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .first { $0.lastPathComponent.hasPrefix(".publish-") }!
                try fm.moveItem(at: stage, to: moved)
                try fm.createDirectory(at: stage, withIntermediateDirectories: false)
                try Data("unrelated".utf8).write(to: stage.appending(path: "keep.txt"))
                replacementFolder = stage
            }
            fatalError("Replaced staging directory published")
        } catch BookPublication.Failure.incomplete {}
        let foreign = try String(contentsOf: replacementFolder!.appending(path: "keep.txt"), encoding: .utf8)
        precondition(foreign == "unrelated")
        let occupied = UUID()
        let link = root.appending(path: "Translation-\(job.id)-\(occupied)")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let other = try package.publish(in: root, id: occupied)
        let destination = try fm.destinationOfSymbolicLink(atPath: link.path)
        precondition(other != link && destination == folder.path)
        print("PASS staging substitution preserves unrelated directory and occupied symlink triggers save-as")
        print("PASS unsupported provider, project conflict, approved target binding, simulated commit and tampered chapter rejection")
        let review = try String(contentsOf: folder.appending(path: "review.txt"), encoding: .utf8)
        let manifest = try String(contentsOf: folder.appending(path: "coverage.txt"), encoding: .utf8)
        precondition(review.contains("修订稿 · 待核对") && review.contains("目录引用失效") &&
                     review.contains("trial → 试验") && review.contains("第 1 段"))
        precondition(manifest.split(separator: "\n").count == blocks.count + 1 &&
                     manifest.contains("2\t6\t保留原件") && manifest.contains("2\t7\t缺少图或公式"))
        let plain = BookTranslation.Configuration(book: "clean", generation: 1, revision: "B", model: "local", glossary: "trial=试验")
        let clean = BookTranslation(id: UUID(), config: plain, title: "完整", total: 1, completed: 1, phase: .draft)
        let acronym = BookTranslation.Configuration(book: "AI", generation: 1, revision: "B", model: "local",
                                                     glossary: "intelligence=AI")
        let termJob = BookTranslation(id: UUID(), config: acronym, title: "词界", total: 1, completed: 1, phase: .draft)
        for (translation, flagged) in [("TRIAL", true), ("AI模型", false), ("TRIAL AI", false), ("ai", true)] {
            let row = Block(id: 0, unit: 0, source: "Intelligence", translation: translation)
            let audit = try BookTranslationCoverage(job: termJob, blocks: [row])
            precondition(audit.needsReview == flagged)
        }
        let final = try BookTranslationExport.publish(clean, blocks: [blocks[0]], parent: root, edition: "校对稿",
                                                      catalog: .init(units: 1))
        let file = try String(contentsOf: final.appending(path: "review.txt"), encoding: .utf8)
        precondition(file.hasPrefix("校对稿。") && file.contains("待核对 0 段"))
        print("PASS complete and disputed edition labels, numbered coverage manifest and review report")
    }
}
