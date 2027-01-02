import CoreGraphics
import Foundation
import PDFCatalogCore
@_spi(PDFRendering) import PDFCore
@_spi(PDFRendering) import GraphicsCore

/// Exercise the production library models and writeback comparison without
/// the application, a database, a system PDF view or any test-only adapters.
@main struct PDFLibraryMarksCheck {
    private static func checkToolArtwork() throws {
        let view = CGRect(x: 0, y: 0, width: 240, height: 160)
        let points = [CGPoint(x: 28, y: 80), CGPoint(x: 208, y: 80)]
        let red = ReaderPDFAnnotationStyle.Color(red: 1, green: 0, blue: 0, alpha: 0.8)
        let pen = ReaderPDFPenStyle(width: 12, opacity: 0.5, variableWidth: true, color: red)
        func alpha(_ artwork: ReaderPDFToolArtwork, at points: [CGPoint]) throws -> [UInt8] {
            guard let (pixel, frame) = try artwork.raster(in: view, scale: 1, yUp: true) else {
                throw PDFUnsupported("empty tool artwork")
            }
            return points.map { point in
                let x = Int(point.x - frame.minX), y = Int(view.height - 1 - point.y - frame.minY)
                guard (0..<pixel.width).contains(x), (0..<pixel.height).contains(y) else { return 0 }
                return pixel.bytes[y * pixel.bytesPerRow + 4 * x + 3]
            }
        }
        let selection = ReaderPDFToolArtwork.selectionOutline(
            boxes: [CGRect(x: 20, y: 20, width: 180, height: 120)], solid: [],
            handles: [(CGPoint(x: 60, y: 80), false), (CGPoint(x: 120, y: 80), true)],
            handleSize: 12, markup: false, accent: red, blue: .init(red: 0, green: 0.4, blue: 1, alpha: 1))
        let corners = [CGPoint(x: 54, y: 74), CGPoint(x: 114, y: 74), CGPoint(x: 120, y: 80)]
        let samples = try alpha(selection, at: corners)
        guard samples[0] > 240, samples[1] < 10, samples[2] == 255 else {
            throw PDFUnsupported("Metal selection handles and rounded corners")
        }
        let centers = [CGPoint(x: 80, y: 80), CGPoint(x: 120, y: 80), CGPoint(x: 160, y: 80)]
        let stroke = ReaderPDFPenDrawing.artwork([[points[0]] + centers + [points[1]]], style: pen)
        guard try alpha(stroke, at: centers) == [102, 102, 102] else {
            throw PDFUnsupported("translucent pressure joints")
        }
        let heads = [CGPoint(x: 179, y: 71), CGPoint(x: 179, y: 89), CGPoint(x: 57, y: 71), CGPoint(x: 57, y: 89)]
        for line in [ReaderPDFShapeStyle.Line.solid, .dashed] {
            var style = ReaderPDFShapeStyle(width: 12, line: line, ends: .doubleArrow, opacity: 0.5, stroke: red)
            let arrows = ReaderPDFShapeDrawing.artwork(.arrow, style: style, bounds: view, endpoints: points)
            guard try alpha(arrows, at: heads).allSatisfy({ abs(Int($0) - 102) <= 2 }) else {
                throw PDFUnsupported("closed arrowhead coverage or opacity")
            }
            style.ends = .none
            let shaft = ReaderPDFShapeDrawing.artwork(.arrow, style: style, bounds: view, endpoints: points)
            guard try alpha(shaft, at: heads) == [0, 0, 0, 0] else { throw PDFUnsupported("plain line head") }
        }
        var oval = ReaderPDFShapeStyle(width: 2, pattern: .dots, stroke: nil)
        oval.patternRotation = 45
        let bounds = CGRect(x: 35, y: 25, width: 170, height: 110)
        let hatched = ReaderPDFShapeDrawing.artwork(.ellipse, style: oval, bounds: bounds)
        guard let (pixels, frame) = try hatched.raster(in: view, scale: 2, yUp: true),
              pixels.bytes.count > 4096, pixels.bytes.contains(where: { $0 != 0 }),
              frame.contains(CGRect(x: 40, y: 30, width: 160, height: 100)),
              try alpha(hatched, at: [CGPoint(x: 37, y: 27), CGPoint(x: 203, y: 133)]) == [0, 0]
        else { throw PDFUnsupported("rotated hatch clipping") }
        print("Verified Metal tool previews, translucent pressure joints, arrowheads and rotated hatch clipping")
    }

    private static func checkStampArtwork() async throws {
        let blue = ReaderPDFStamp.Standard.draft.color
        let colored = ReaderPDFStamp(text: "审核ผ่าน", standard: nil, color: blue)
        let draft = ReaderPDFStamp(text: "", standard: nil, color: blue, timestamp: .dateAndTime)
            .applied(at: Date(timeIntervalSince1970: 0), timeZone: TimeZone(secondsFromGMT: 0)!)
        for stamp in ReaderPDFStamp.standardStamps.map({ $0.applied() }) + [colored, draft] {
            guard let pixels = try await ReaderPDFAnnotations.stampPreviewPixels(stamp, width: 180, height: 76),
                  pixels.bytes[3] == 0,
                  stride(from: 3, to: pixels.bytes.count, by: 4).contains(where: { pixels.bytes[$0] > 240 }) else {
                throw PDFUnsupported("Metal stamp preview for \(stamp.accessibleName)")
            }
        }

        var canvas = try RasterCanvas(width: 20, height: 10)
        let red = try RasterCanvas(width: 10, height: 5, background: SIMD4(128, 0, 0, 128))
        try canvas.draw(red.pixels(), x: 0, y: 0)
        let original = try canvas.pixels()
        guard let appearance = try ReaderPDFSignatureAppearance.importingPixels(original),
              appearance.pixels()?.bytes == original.bytes else {
            throw PDFUnsupported("stamp image PNG round trip")
        }
        let rotated = try original.rotated(quarterTurns: 1)
        guard rotated.width == 10, rotated.height == 20, rotated.bytes[4 * 9 + 3] == 128,
              rotated.bytes[3] == 0, try rotated.rotated(quarterTurns: -1).bytes == original.bytes else {
            throw PDFUnsupported("stamp image rotation and alpha")
        }
        let stamp = ReaderPDFStamp(text: "Image", standard: nil, color: blue, image: appearance, rotation: 90)
        let bounds = CGRect(x: 0, y: 0, width: 40, height: 80)
        let mark = ReaderPDFMark(bookID: "stamp-test", pageIndex: 0, pageID: "page", bounds: bounds, kind: .stamp,
                                 contents: stamp.text, stamp: stamp)
        guard let preview = try await ReaderPDFAnnotations.stampPreviewPixels(stamp, width: 40, height: 80),
              let saved = try ReaderPDFAnnotations.independentSnapshot(mark, page: 1),
              try saved.rasterAppearance(width: 40, height: 80).bytes == preview.bytes,
              preview.bytes[(59 * 40 + 9) * 4 + 3] == 128,
              preview.bytes[(19 * 40 + 9) * 4 + 3] == 0 else {
            throw PDFUnsupported("preview and saved image stamp appearance")
        }
        let empty = try PDFOutput()
        try empty.drawPage(in: Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 40, height: 80))) { _ in }
        let reading = try PDFReadingDocument(data: PDFEditingDocument.snapshotting(empty.finish(), removing: [:], adding: [saved]))
        guard let samples = try await reading.stampPixels(page: 1, index: 0), samples.bytes == original.bytes else {
            throw PDFUnsupported("transparent stamp source pixels after save")
        }
        let cropped = try ReaderPDFAnnotations.croppingImageStamp(mark,
            to: Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 0.5, height: 1)), pageRotation: 0)
        guard let kept = cropped.stamp?.image?.pixels(), kept.width == 20, kept.height == 5,
              kept.bytes[3] == 128, kept.bytes[4 * 19 + 3] == 0,
              abs(cropped.bounds.minX) < 0.001, abs(cropped.bounds.width - 20) < 0.001,
              abs(cropped.bounds.height - 80) < 0.001 else {
            throw PDFUnsupported("crop rotated image stamp")
        }
        print("Metal stamp previews, authored output, PNG alpha and rotated crop passed")
    }

    static func main() async throws {
        try checkToolArtwork()
        try await checkStampArtwork()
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
        try await checkContent(file: destination, pageID: inserted, output: output)
        print("Verified queued page edits, navigation and split", file.lastPathComponent)
    }
}
