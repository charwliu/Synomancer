import Foundation
import PDFCatalogCore
import PDFCore

/// Exercise the production library models and writeback comparison without
/// the application, a database, a system PDF view or any test-only adapters.
@main struct PDFLibraryMarksCheck {
    static func main() throws {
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
            try reopened.forEachAnnotation(on: number) { record, dictionary in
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
}
