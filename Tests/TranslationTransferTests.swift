import CoreGraphics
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
            let first = try await mac.commit(active, blockID: 0, output: "试验 12", truncated: false)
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
        let second = try await mac.commit(resumed, blockID: 1, output: "第二段", truncated: false)
        let third = try await mac.commit(second, blockID: 2, output: "", truncated: false)
        let draft = try await mac.commit(third, blockID: 3, output: "最后一段", truncated: false)
        let pdfHash = String(repeating: "a", count: 64)
        let raw = try await mac.draft(draft)
        try await mac.milestone(draft.id, .init(message: "PDF", pdf: pdfHash,
            draftDigest: TranslationTransfer.draftDigest(raw.map(\.translation))))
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
        var malformed = packet
        malformed.deliveredPDF = "invalid"
        let invalidHash = malformed
        try await rejects { _ = try await pad.receive(invalidHash, for: restored) }
        let complete = try await pad.receive(packet, for: restored)
        precondition(complete.deliveredPDF == pdfHash)
        print("PASS transferred PDF hash, invalid digest rollback and partial draft continuation")
        try await rejects { _ = try await pad.receive(packet, for: restored) }
        let rows = try await pad.draft(complete)
        precondition(complete.issues == 1 && complete.phase == .draft && rows.map(\.translation) == packet.translations)
        let published = try BookTranslationExport.publish(complete, blocks: rows, parent: root)
        let sameID = UUID()
        let destinations = try await withThrowingTaskGroup(of: URL.self) { group in
            for index in 0..<2 {
                group.addTask {
                    let content = Data("device-\(index)".utf8)
                    let files = ["main.tex": content, "unit-1.tex": content, "README.txt": content,
                                 "review.txt": content, "coverage.txt": content, "glossary.txt": content]
                    return try BookPublication(kind: .project(complete.id), files: files).publish(in: root, id: sameID)
                }
            }
            var output = Set<URL>()
            for try await folder in group { output.insert(folder) }
            return output
        }
        precondition(destinations.count == 2)
        var authors = Set<String>()
        for folder in destinations {
            let main = try String(contentsOf: folder.appending(path: "main.tex"), encoding: .utf8)
            let chapter = try String(contentsOf: folder.appending(path: "unit-1.tex"), encoding: .utf8)
            precondition(main == chapter)
            authors.insert(main)
        }
        precondition(authors == ["device-0", "device-1"])
        print("PASS concurrent same-name publication preserves both complete projects")
        precondition(FileManager.default.fileExists(atPath: published.appending(path: "main.tex").path))
        print("PASS restart, duplicate, conflicting prefix, provenance, rollback, gaps and LaTeX publication")

        // Device encoders may produce different bytes from an identical embedded source.
        // Sentinel data lets us verify that the receiver never imports the sender's bytes.
        var fromMac = input
        fromMac[2].issue = nil
        fromMac[2].structure = .init(kind: .figure, offset: 12, png: Data("sender".utf8), originalHash: "same")
        fromMac[0].structure = .init(kind: .paragraph, offset: 0,
            references: [.init(target: 2, footnote: false)])
        var fromPad = fromMac
        fromPad[2].structure?.png = Data("receiver".utf8)
        var firstConfig = sender
        var secondConfig = receiver
        firstConfig.template = "structured-v2"
        secondConfig.template = "structured-v2"
        let previous = try await pad.start(config: secondConfig, title: "图文", blocks: fromPad, action: UUID())
        firstConfig.template = "linked-v3"
        secondConfig.template = "linked-v3"
        let prepared = try await pad.start(config: secondConfig, title: "图文", blocks: fromPad, action: UUID())
        let localMac = try await mac.start(config: firstConfig, title: "图文", blocks: fromMac, action: UUID())
        var current = try await mac.begin(localMac)
        for item in fromMac {
            let reply = "图文测试"
            current = try await mac.commit(current, blockID: item.id, output: reply, truncated: false)
        }
        let updated = try await mac.transfer(current)
        var different = fromPad
        different[2].structure?.originalHash = "other"
        try await rejects { try updated.verify(secondConfig, rows: different) }
        different = fromPad
        different[0].structure?.references = [.init(target: 1, footnote: false)]
        try await rejects { try updated.verify(secondConfig, rows: different) }
        precondition(prepared.id != previous.id)
        let imported = try await pad.receive(updated, for: prepared)
        let finished = try await pad.draft(imported)
        precondition(imported.id != complete.id && finished[2].translation == nil)
        precondition(finished[0].structure?.references?.first?.target == 2)
        precondition(finished[2].structure?.png == Data("receiver".utf8))
        print("PASS structured template separation, original asset binding and device-local encoding")

        firstConfig.template = "pdf-layout-v1"
        secondConfig.template = "pdf-layout-v1"
        fromMac[2].structure?.pdfRegion = CGRect(x: 20, y: 30, width: 200, height: 100)
        fromPad[2].structure?.pdfRegion = CGRect(x: 20, y: 30.00000001, width: 200, height: 100)
        let pdfLocal = try await mac.start(config: firstConfig, title: "PDF", blocks: fromMac, action: UUID())
        let pdfPad = try await pad.start(config: secondConfig, title: "PDF", blocks: fromPad, action: UUID())
        precondition(pdfPad.id != prepared.id && pdfLocal.id != localMac.id)
        let pdfRequest = try await pad.transfer(pdfPad)
        try pdfRequest.verify(firstConfig, rows: fromMac)
        fromMac[2].structure?.pdfRegion?.origin.x += 20
        try await rejects { try pdfRequest.verify(firstConfig, rows: fromMac) }
        print("PASS PDF template isolation, floating-point tolerance and wrong placement rejection")

        firstConfig.template = "tables-v4"
        secondConfig.template = "tables-v4"
        let grid: [BookTranslation.Block] = [
            .init(id: 0, unit: 0, source: "Area", structure: .init(kind: .tableCell, offset: 0,
                cell: .init(position: 0, columns: 2, count: 3,
                            placement: .init(row: 0, column: 0, rowSpan: 1, columnSpan: 2, header: true, rows: 2, headerRows: 1)))),
            .init(id: 1, unit: 0, source: "East", structure: .init(kind: .tableCell, offset: 5,
                cell: .init(position: 1, columns: 2, count: 3,
                            placement: .init(row: 1, column: 0, rowSpan: 1, columnSpan: 1, header: false, rows: 2, headerRows: 1)))),
            .init(id: 2, unit: 0, source: "West", structure: .init(kind: .tableCell, offset: 10,
                cell: .init(position: 2, columns: 2, count: 3,
                            placement: .init(row: 1, column: 1, rowSpan: 1, columnSpan: 1, header: false, rows: 2, headerRows: 1))))
        ]
        let incoming = try await pad.start(config: secondConfig, title: "表格", blocks: grid, action: UUID())
        let outgoing = try await mac.start(config: firstConfig, title: "表格", blocks: grid, action: UUID())
        precondition(incoming.id != prepared.id && outgoing.id != localMac.id)
        var running = try await mac.begin(outgoing)
        for (i, text) in ["地区", "东部", "西部"].enumerated() {
            running = try await mac.commit(running, blockID: i, output: text, truncated: false)
        }
        let transfer = try await mac.transfer(running)
        var changedGrid = grid
        changedGrid[0].structure?.cell?.placement = .init(row: 0, column: 0, rowSpan: 1, columnSpan: 1,
                                                        header: true, rows: 2, headerRows: 1)
        try await rejects { try transfer.verify(secondConfig, rows: changedGrid) }
        let receivedGrid = try await pad.receive(transfer, for: incoming)
        let translated = try await pad.draft(receivedGrid)
        let tableFolder = try BookTranslationExport.publish(receivedGrid, blocks: translated, parent: root)
        let table = try String(contentsOf: tableFolder.appending(path: "unit-1.tex"), encoding: .utf8)
        precondition(table.contains(#"\SetCell[r=1,c=2]{l,font=\bfseries} {地区}"#))
        print("PASS table template separation, span binding, imported header and local table publication")
    }
}
