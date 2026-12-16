import Foundation

@main struct TranslationTransferTests {
    @MainActor static func rejects(_ operation: () async throws -> Void) async throws {
        do { try await operation(); fatalError("Unexpectedly accepted a conflicting transfer") }
        catch is TranslationFailure {}
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let pad = try BookTranslationStore(url: root.appending(path: "pad.sqlite"))
        let mac = try BookTranslationStore(url: root.appending(path: "mac.sqlite"))
        let input = try BookTranslation.Block.split([["Private source 12", "Second"], [], ["Last"]])
        func config(_ model: String) -> BookTranslation.Configuration {
            .init(book: "book", generation: 1, revision: "edition", model: model, glossary: "Trial=试验")
        }
        let receiver = config(TranslationTransfer.receiver)
        let sender = config("KernStride synthetic")
        if CommandLine.arguments[2] == "prepare" {
            let local = try await pad.start(config: receiver, title: "测试", blocks: input, action: UUID())
            let request = try await pad.transfer(local)
            let url = try await request.write(to: root)
            let contents = try String(contentsOf: url, encoding: .utf8)
            precondition(!contents.contains("Private source"))
            let file = try await TranslationTransfer.read(url)
            try file.verify(sender, rows: input)
            let other = try BookTranslation.Block.split([["Changed", "Second"], [], ["Last"]])
            try await rejects { try file.verify(sender, rows: other) }
            try await rejects { _ = try await pad.start(config: receiver, title: "取文变化", blocks: other, action: UUID()) }
            let link = root.appending(path: "link.json")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
            try await rejects { _ = try await TranslationTransfer.read(link) }
            let fromMac = try await mac.start(config: sender, title: "同书", blocks: input, action: UUID())
            precondition(fromMac.id != local.id)
            let active = try await mac.begin(fromMac)
            let first = try await mac.commit(active, blockID: 0, output: #"{"id":0,"translation":"试验 12"}"#, truncated: false)
            let partial = try await mac.transfer(first)
            let accepted = try await pad.receive(partial, for: local)
            precondition(accepted.completed == 1 && accepted.phase == .paused)
            try await rejects { _ = try await pad.receive(partial, for: accepted) }
            let stopped = try await pad.stop(accepted, cancel: true)
            try await rejects { _ = try await pad.receive(partial, for: stopped) }
            print("PASS isolated IDs, request without source, changed input, partial transfer and cancellation")
            return
        }
        let stopped = try await pad.history().first!
        precondition(stopped.phase == .cancelled && stopped.completed == 1)
        let restored = try await pad.restartReceiver(stopped)
        let dedup = try await pad.start(config: receiver, title: "同书", blocks: input, action: UUID())
        precondition(restored.id == dedup.id)
        let resumed = try await mac.begin(mac.history().first!)
        let second = try await mac.commit(resumed, blockID: 1, output: #"{"id":1,"translation":"第二段"}"#, truncated: false)
        let third = try await mac.commit(second, blockID: 2, output: "", truncated: false)
        let draft = try await mac.commit(third, blockID: 3, output: #"{"id":3,"translation":"最后一段"}"#, truncated: false)
        let url = try await mac.transfer(draft).write(to: root)
        let packet = try await TranslationTransfer.read(url)
        func bad(_ translations: [String?], other: Bool = false) -> TranslationTransfer {
            .init(version: 1, book: packet.book, revision: packet.revision, glossary: packet.glossary,
                  sourceHash: packet.sourceHash, total: packet.total,
                  origin: other ? .init(job: UUID(), model: sender.model) : packet.origin, translations: translations)
        }
        for invalid in [bad(packet.translations, other: true), bad(["冲突", "第二段"]),
                        bad(["试验 12", "第二段", "虚构"]), bad(["试验 12", "第二段", nil, " "])] {
            try await rejects { _ = try await pad.receive(invalid, for: restored) }
            let after = try await pad.history().first!
            precondition(after.completed == 1 && after.revision == restored.revision)
        }
        let complete = try await pad.receive(packet, for: restored)
        try await rejects { _ = try await pad.receive(packet, for: restored) }
        let rows = try await pad.draft(complete)
        precondition(complete.issues == 1 && complete.phase == .draft && rows.map(\.translation) == packet.translations)
        let published = try BookTranslationExport.publish(complete, blocks: rows, parent: root)
        precondition(FileManager.default.fileExists(atPath: published.appending(path: "main.tex").path))
        print("PASS restart, duplicate, conflicting prefix, provenance, rollback, gaps and LaTeX publication")
    }
}
