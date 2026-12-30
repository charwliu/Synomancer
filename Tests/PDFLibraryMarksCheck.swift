import Foundation
import PDFCatalogCore
import PDFCore

/// Exercise the production library models and writeback comparison without
/// the application, a database, a system PDF view or any test-only adapters.
@main struct PDFLibraryMarksCheck {
    static func main() async throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let originals = CommandLine.arguments.dropFirst(2)
        precondition(!originals.isEmpty)
        let scope = ReaderBookGeneration(bookID: String(repeating: "a", count: 64), number: 3)
        let version = "p0000000000000001-" + UUID().uuidString
        let encoded = ReaderPDFAnnotations.appearanceBytes("Helv#232012#2320Tf")
        precondition(encoded == Array("/Helv 12 Tf".utf8))
        for path in originals {
            let file = URL(fileURLWithPath: path)
            let saved = output.appendingPathComponent(file.lastPathComponent)
            guard let catalog = PDFCatalogSource(url: saved) else { throw PDFUnsupported("saved sample") }
            let pages = (0..<catalog.pageCount).map(ReaderPDFAnchor.originalID)
            try await checkCommands(file: file, pages: pages, output: output)
            let order = ReaderPDFPageOrder(pages)
            let numbers = pages.indices.map { Optional($0 + 1) }
            func compare(_ source: PDFCatalogSource, entries: [ReaderPDFEmbeddedAnnotation] = [],
                         marks: [ReaderPDFMark] = [], indices: [Int?]? = nil, reserved: Bool = false,
                         current: String? = nil) throws -> [ReaderPDFMarkEdit] {
                try ReaderPDFAnnotationChanges(catalog: source, scope: scope, indices: indices ?? numbers,
                    selected: pages, entries: entries,
                    versions: Dictionary(uniqueKeysWithValues: marks.map { ($0.id, current ?? version) }),
                    marks: marks, isReserved: { _ in reserved }).edits
            }
            let edits = try compare(catalog)
            var marks = edits.compactMap(\.after)
            guard marks.count == 8, edits.allSatisfy({ $0.before == nil }),
                  marks.map(\.kind) == [.highlight, .note, .ink, .textBox, .ellipse, .arrow, .rectangle, .rectangle],
                  marks[1].contents == "复核 ✓", marks[2].paths?.first?.count == 2,
                  marks[3].contents == "注释 PDF", marks[6].vertexShape?.closed == false,
                  marks[7].vertexShape?.closed == true else {
                throw PDFUnsupported("library annotations \(marks.map(\.kind))")
            }
            for mark in marks {
                let decoded = try JSONDecoder().decode(ReaderPDFMark.self, from: JSONEncoder().encode(mark))
                precondition(decoded == mark && mark.hasValidGeometry && mark.libraryGeneration == 3)
            }
            do {
                _ = try compare(catalog, reserved: true)
                preconditionFailure("reused an existing library identity")
            } catch ReaderPDFAnnotationChanges.Failure.conflict {}
            let manifest = marks.map { ReaderPDFEmbeddedAnnotation(id: $0.id, pageID: pages[$0.pageIndex], version: version) }
            let number = marks[1].pageIndex + 1
            var importedNote = marks[1]
            importedNote.nativeStyle = ReaderPDFAnnotationStyle(displayed: true, printed: true,
                                                               noteIcon: PDFTextAnnotationIconType.help.rawValue)
            let rebuilt = try ReaderPDFAnnotations.rebuiltSnapshot(importedNote, page: number)
            precondition(rebuilt?.noteIcon == .help)
            let unchanged = try compare(catalog, entries: manifest, marks: marks)
            precondition(unchanged.isEmpty)
            do {
                _ = try compare(catalog, entries: manifest + [manifest[0]], marks: marks)
                preconditionFailure("duplicate manifest identity")
            } catch ReaderPDFAnnotationChanges.Failure.invalid {}
            let previous = marks
            marks[1].contents = "已校对 ✓"
            marks[1].completed = true
            marks[1].reviewer = "Reader"
            let reviews = ReaderPDFAnnotations.reviewsForExport(marks, order: order, defaults: [:])
            let snapshots = try marks.map { mark in
                guard let snapshot = try ReaderPDFAnnotations.independentSnapshot(mark, page: mark.pageIndex + 1) else {
                    throw PDFUnsupported("snapshot \(mark.kind)")
                }
                return snapshot
            }
            let data = try PDFEditingDocument.snapshotting(Data(contentsOf: file), removing: [:], adding: snapshots,
                reviews: reviews[number - 1])
            let result = output.appendingPathComponent("library-marks-" + file.lastPathComponent)
            try data.write(to: result, options: .withoutOverwriting)
            guard let reopened = PDFCatalogSource(url: result), reopened.pageCount == pages.count else {
                throw PDFUnsupported("reopen library marks")
            }
            var checked = false
            try ReaderPDFAnnotationSource(reopened).forEachAnnotation(on: number) { record, dictionary in
                guard record.name == marks[1].id else { return }
                let imported = ReaderPDFAnnotations.importedMark(record, in: dictionary, index: number - 1, scope: scope)
                precondition(imported?.completed == true && imported?.reviewer == "Reader" && imported?.contents == "已校对 ✓")
                checked = true
            }
            precondition(checked)
            let updated = try compare(reopened, entries: manifest, marks: previous)
            precondition(updated.count == 1 && updated.contains { $0.before == previous[1] && $0.after?.contents == marks[1].contents })
            let stale = try compare(reopened, entries: manifest, marks: previous, current: "changed")
            precondition(stale.isEmpty)
            let unchangedLegacy = try compare(reopened, entries: manifest, marks: marks)
            precondition(unchangedLegacy.isEmpty)
            // Exercise both import branches with real file annotations, then
            // project their JSON-backed history into a fresh copy of the book.
            let editor = try PDFEditingDocument(data: Data(contentsOf: saved))
            let visible = try await PDFReadingDocument(data: Data(contentsOf: saved)).annotations(number)
            guard let note = visible.first(where: { $0.identifier == previous[1].id }) else {
                throw PDFUnsupported("missing library review target")
            }
            let states: [PDFReviewState] = [.accepted, .rejected, .cancelled, .completed, .reset]
            try await editor.apply(states.map {
                PDFEdit(page: number, action: .review(index: note.id, state: $0, author: "Review " + $0.rawValue))
            }, expected: editor.revision)
            let reviewed = await editor.data
            guard let reviewedCatalog = PDFCatalogSource(url: file, data: reviewed) else {
                throw PDFUnsupported("reviewed library file")
            }
            let changed = try compare(reviewedCatalog, entries: manifest, marks: previous)
            let fresh = try compare(reviewedCatalog).compactMap(\.after)
            guard changed.count == 1, let updatedNote = changed.first?.after,
                  let history = updatedNote.reviewHistory, history.map(\.state) == states,
                  fresh.first(where: { $0.id == updatedNote.id })?.reviewHistory == history,
                  updatedNote.completed == false, updatedNote.reviewer == "Review None",
                  updatedNote.contents == previous[1].contents else { throw PDFUnsupported("library review import") }
            let decoded = try JSONDecoder().decode(ReaderPDFMark.self, from: JSONEncoder().encode(updatedNote))
            precondition(decoded == updatedNote)
            var synced = previous
            synced[1] = decoded
            let same = try compare(reviewedCatalog, entries: manifest, marks: synced)
            precondition(same.isEmpty)
            let histories = ReaderPDFAnnotations.reviewHistoriesForExport(synced, order: order)
            let syncedSnapshots = try synced.compactMap { try ReaderPDFAnnotations.independentSnapshot($0, page: $0.pageIndex + 1) }
            precondition(syncedSnapshots.count == synced.count)
            let archived = try PDFEditingDocument.snapshotting(Data(contentsOf: file), removing: [:],
                adding: syncedSnapshots, reviewHistories: histories)
            let archive = output.appendingPathComponent("review-history-" + file.lastPathComponent)
            try archived.write(to: archive, options: .withoutOverwriting)
            let back = try await PDFReadingDocument(data: archived).annotations(number)
            precondition(back.first(where: { $0.identifier == decoded.id })?.reviewHistory == history)
            synced[1].completed = true
            synced[1].reviewer = "Library"
            synced[1].reviewedAt = Date()
            let extended = ReaderPDFAnnotations.reviewHistoriesForExport(synced, order: order)
            precondition(extended[decoded.id]?.map(\.state) == states + [.completed])
            print("Verified five review states through library import, JSON and export", file.lastPathComponent)
            let removed = try PDFEditingDocument.snapshotting(data, removing: [marks[1].id: number], adding: [], reviews: [:])
            guard let withoutNote = PDFCatalogSource(url: file, data: removed) else { throw PDFUnsupported("remove note") }
            let deleted = try compare(withoutNote, entries: manifest, marks: marks)
            precondition(deleted.count == 1 && deleted.contains { $0.before == marks[1] && $0.after == nil })
            var missing = numbers
            missing[number - 1] = nil
            let skipped = try compare(withoutNote, entries: manifest, marks: marks, indices: missing)
            precondition(skipped.isEmpty)
            print("Verified eight library marks, review, edit, conflict and deletion", file.lastPathComponent)
        }
    }

    private static func checkCommands(file: URL, pages: [String], output: URL) async throws {
        typealias Command = ReaderPDFEditing.Command
        let source = try Data(contentsOf: file)
        let ids = Array(pages.prefix(3))
        guard ids.count == 3, case .extracted(let sample) = try await ReaderPDFEditing.exportPages(
            .extract(Set(ids)), source: source, pageIDs: pages) else { throw PDFUnsupported("extract sample") }
        let blank = UUID()
        var current = (pages: ids, data: sample)
        func apply(_ command: Command) throws {
            let bytes = try JSONEncoder().encode(command)
            let decoded = try JSONDecoder().decode(Command.self, from: bytes)
            current = try ReaderPDFEditing.organize(decoded, pages: current.pages, editID: blank, data: current.data)
        }

        // Read an existing queue payload without using the current encoder.
        let legacy = Data(#"{"move":{"_0":["original-1"],"_1":"earlier"}}"#.utf8)
        guard case .move(let selected, .earlier) = try JSONDecoder().decode(Command.self, from: legacy),
              selected == ["original-1"] else { throw PDFUnsupported("legacy move") }
        let bounds = CGRect(x: 40, y: 40, width: 32, height: 20)
        let old = ReaderPDFPageContent.Object(bounds: bounds, text: "旧", image: nil)
        let prepared: [Command] = [
            .translate(.init(pageID: ids[0], items: [old], dx: 2, dy: 1)),
            .bodyText(.init(pageID: ids[0], original: .init(point: bounds.origin, string: "旧"),
                            text: "新", frame: bounds, style: .init(), alignment: .left)),
            .image(.init(region: .init(pageID: ids[0], bounds: bounds), data: nil,
                         target: .init(name: "Im1", occurrence: 1), removesTarget: true))
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for command in prepared {
            let bytes = try encoder.encode(command)
            let decoded = try JSONDecoder().decode(Command.self, from: bytes)
            guard decoded.hasPreparedSnapshot, !decoded.needsInsertedDocument, decoded.preservesViewport,
                  try encoder.encode(decoded) == bytes else { throw PDFUnsupported("prepared edit payload") }
            do {
                try apply(decoded)
                throw PDFUnsupported("prepared content applied twice")
            } catch ReaderFailure.unsupportedPDFEdit {}
        }
        try apply(.blank(after: ids[0]))
        let inserted = blank.uuidString
        guard current.pages == [ids[0], inserted, ids[1], ids[2]] else { throw PDFUnsupported("blank") }
        do {
            try apply(.blank(after: ids[0]))
            throw PDFUnsupported("duplicate page identifier accepted")
        } catch ReaderFailure.unsupportedPDFEdit {}
        try apply(.move([inserted], .earlier))
        try apply(.rotate([ids[2]], 90))
        try apply(.delete([ids[2]]))
        try apply(.link(.init(regions: [.init(pageID: inserted, bounds: bounds)],
                              destination: .page(ids[0]))))
        try apply(.outline(.add(label: "书库目标", pageID: ids[0])))
        try apply(.reorder([ids[1], inserted, ids[0]]))
        let destination = output.appendingPathComponent("commands-" + file.lastPathComponent)
        try current.data.write(to: destination, options: .atomic)
        let saved = try Data(contentsOf: destination)
        let reader = try PDFReadingDocument(data: saved)
        let outline = try await reader.outline()
        let links = try await reader.annotations(2)
        guard current.pages == [ids[1], inserted, ids[0]],
              outline.contains(where: { $0.title == "书库目标" && $0.link == .page(3) }),
              links.contains(where: { $0.link == .page(3) }),
              case .split(let index, let left, let right) = try await ReaderPDFEditing.exportPages(
                .split(before: inserted), source: saved, pageIDs: current.pages),
              index == 1, try PDFReadingSnapshot(data: left).count == 1,
              try PDFReadingSnapshot(data: right).count == 2,
              try Data(contentsOf: file) == source else { throw PDFUnsupported("library command round trip") }
        try checkContent(file: destination, pageID: inserted, output: output)
        print("Verified queued page edits, navigation and split", file.lastPathComponent)
    }
}
