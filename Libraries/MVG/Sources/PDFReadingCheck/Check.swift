@_spi(Rendering) import GraphicsCore
import CoreGraphics
import Foundation
import PDFCatalogCore
@_spi(PDFRendering) import PDFCore

@main struct Check {
    static func main() async throws {
        guard CommandLine.arguments.count > 1 else { throw PDFUnsupported("expected PDF paths") }
        if CommandLine.arguments.count > 2, let output = ProcessInfo.processInfo.environment["PDF_READING_OUTPUT"] {
            let books = try CommandLine.arguments.dropFirst().map { path in
                let file = URL(fileURLWithPath: path)
                return (title: file.deletingPathExtension().lastPathComponent, data: try Data(contentsOf: file))
            }
            let url = URL(fileURLWithPath: output).appendingPathComponent("merged-books.pdf")
            try PDFEditingDocument.merging(books).write(to: url, options: .atomic)
            let merged = try PDFReadingDocument(data: Data(contentsOf: url))
            let groups = try await merged.outline().filter { $0.level == 0 }
            guard groups.map(\.title) == books.map(\.title) else { throw PDFUnsupported("merge titles") }
            var offset = 0
            for (group, book) in zip(groups, books) {
                let source = try PDFReadingSnapshot(data: book.data)
                guard group.link == .page(offset + 1) else { throw PDFUnsupported("merge group target") }
                for n in 1...source.count {
                    let page = try await merged.text(offset + n)
                    guard try page.text == source.text(n).text else { throw PDFUnsupported("merged page text") }
                }
                offset += source.count
            }
            guard offset == merged.count else { throw PDFUnsupported("merged page count") }
            print("Verified merged books and text on", offset, "pages")
        }
        for path in CommandLine.arguments.dropFirst() {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let doc = try PDFReadingDocument(data: data)
            var missing = 0
            var clusters = 0
            var lineCount = 0
            var pages = 0
            var previous: PDFReadingPage?
            var crossing: (PDFTextPosition, PDFTextPosition)?
            var term = ""
            for n in 1...doc.count {
                let page = try await doc.text(n)
                let rows = try await doc.lines(n)
                let geometry = try await doc.geometry(n)
                let area = CGRect(origin: .zero, size: geometry.size).insetBy(dx: -0.001, dy: -0.001)
                guard rows.allSatisfy({ !$0.text.isEmpty && area.contains($0.bounds.applying(geometry.userToPage)) })
                else { throw PDFUnsupported("line outside page") }
                lineCount += rows.count
                missing += page.unmapped
                clusters += page.clusters.count
                guard let head = page.clusters.first, let tail = page.clusters.last else { continue }
                pages += 1
                if term.isEmpty && page.text.count >= 10 { term = String(page.text.prefix(10)) }
                guard let first = page.position(at: head.quads[0].topLeft),
                    let last = page.position(at: tail.quads[0].topLeft),
                    try await !doc.selection(from: first, to: last).isEmpty
                else { throw PDFUnsupported("page hit") }
                if crossing == nil, let previous, n == previous.number + 1,
                    let point = previous.clusters.last?.quads.first?.topLeft, let start = previous.position(at: point)
                {
                    crossing = (start, first)
                }
                previous = page
            }
            let labels = await doc.pageLabels()
            print("page labels", labels.count, "translation lines", lineCount)
            let outline = try await doc.outline()
            print("outline", outline.count, "resolved", outline.filter { $0.link != nil }.count)
            let hits = try await doc.find(term)
            guard let hit = hits.first, try await !doc.selection(from: hit.start, to: hit.end).isEmpty else {
                throw PDFUnsupported("search")
            }
            if let (a, b) = crossing {
                let fragments = try await doc.selection(from: b, to: a)
                guard fragments.count == 2, fragments.first?.page == a.page,
                    fragments.last?.page == b.page
                else { throw PDFUnsupported("reverse drag") }
            }
            if let directory = ProcessInfo.processInfo.environment["PDF_READING_OUTPUT"] {
                let pageBounds = try await doc.geometry(1).userBounds
                let center = CGPoint(x: pageBounds.midX, y: pageBounds.midY)
                let note = PDFSnapshotAnnotation(page: 1, name: UUID().uuidString,
                    bounds: CGRect(x: center.x - 9, y: center.y - 9, width: 18, height: 18),
                    contents: "批注样书", author: "Synomancer", modified: nil, opacity: 1,
                    action: .note(at: center, text: "批注样书", color: .yellow))
                let annotated = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [note])
                let snapshot = URL(fileURLWithPath: directory).appendingPathComponent(
                    "snapshot-" + URL(fileURLWithPath: path).lastPathComponent)
                try annotated.write(to: snapshot, options: .withoutOverwriting)
                let restored = try PDFReadingDocument(data: Data(contentsOf: snapshot))
                let marks = try await restored.annotations(1)
                guard let last = marks.last, let identifier = last.identifier, last.contents == "批注样书",
                      last.author == "Synomancer", annotated.starts(with: data) else { throw PDFUnsupported("saved note") }
                let discussion = try PDFEditingDocument(data: annotated)
                try await discussion.apply([.init(page: 1, action: .reply(index: last.id, text: "回复", author: "Reader"))],
                                           expected: discussion.revision)
                let file = snapshot.deletingLastPathComponent().appendingPathComponent("reply-" + snapshot.lastPathComponent)
                try await discussion.data.write(to: file, options: .withoutOverwriting)
                let savedDiscussion = try PDFEditingDocument(data: Data(contentsOf: file))
                try await savedDiscussion.apply([.init(page: 1, action: .comment(index: last.id, text: "已审阅"))],
                                         expected: savedDiscussion.revision)
                let thread = try await PDFReadingDocument(data: savedDiscussion.data).annotations(1)
                guard thread.count == marks.count + 1, thread.last?.replyTo == last.id,
                      thread.last?.popupBounds != nil, thread.last?.contents == "回复",
                      thread.first(where: { $0.id == last.id })?.contents == "已审阅"
                else { throw PDFUnsupported("discussion round trip") }
                let deleted = try PDFEditingDocument.snapshotting(annotated, removing: [identifier: 1], adding: [])
                let clean = try PDFReadingDocument(data: deleted)
                let originalMarks = try await doc.annotations(1)
                let remaining = try await clean.annotations(1)
                guard remaining.map(\.identifier) == originalMarks.map(\.identifier),
                      remaining.map(\.link) == originalMarks.map(\.link),
                      try await clean.text(1).text == doc.text(1).text else { throw PDFUnsupported("removed note") }
                print("verified snapshot note and removal", doc.count)
                let box = CGRect(x: center.x - 20, y: center.y - 12, width: 40, height: 24)
                let ellipse = PathBuffer2D()
                ellipse.ellipse(try PDFGeometry.rect(box.insetBy(dx: 1, dy: 1)))
                let drawing = try PDFSnapshotDrawing(action: .ellipse(box, width: 2, color: .yellow),
                    path: ellipse.elements, stroke: true, fill: .init(red: 0, green: 1, blue: 0), fillOpacity: 0.4, dashes: [4, 3])
                let shape = PDFSnapshotAnnotation(page: 1, name: UUID().uuidString, bounds: box,
                    contents: "虚线椭圆", author: "Synomancer", modified: nil, opacity: 1, drawing: drawing)
                let styled = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [shape])
                let shapeFile = URL(fileURLWithPath: directory).appendingPathComponent(
                    "shape-" + URL(fileURLWithPath: path).lastPathComponent)
                try styled.write(to: shapeFile, options: .withoutOverwriting)
                let reopened = try PDFReadingDocument(data: Data(contentsOf: shapeFile))
                let shapes = try await reopened.annotations(1)
                guard shapes.count == originalMarks.count + 1, shapes.last?.contents == "虚线椭圆",
                      try await reopened.text(1).text == doc.text(1).text else { throw PDFUnsupported("saved shape") }
                guard let catalog = PDFCatalogSource(url: shapeFile) else { throw PDFUnsupported("native source") }
                var adopted: PDFCatalogAnnotation?
                try catalog.forEachAnnotation(on: 1) { annotation, _ in
                    if annotation.name == shapes.last?.identifier { adopted = annotation }
                }
                guard let adopted else { throw PDFUnsupported("native mark") }
                let change = PDFNativeSnapshot(page: 1, original: adopted, identifier: "adopted-shape",
                    delta: CGSize(width: 6, height: 8), comment: "修改原批注", author: "编辑")
                let patched = try PDFEditingDocument.snapshotting(styled, removing: [:], adding: [], native: [change])
                let nativeURL = URL(fileURLWithPath: directory).appendingPathComponent(
                    "native-" + URL(fileURLWithPath: path).lastPathComponent)
                try patched.write(to: nativeURL, options: .withoutOverwriting)
                let adoptedReader = try PDFReadingDocument(data: Data(contentsOf: nativeURL))
                let imported = try await adoptedReader.annotations(1)
                guard patched.starts(with: styled), imported.count == shapes.count,
                      imported.last?.identifier == "adopted-shape", imported.last?.contents == "修改原批注",
                      imported.last?.author == "编辑", try await adoptedReader.text(1).text == doc.text(1).text,
                      imported.dropLast().map(\.link) == originalMarks.map(\.link)
                else { throw PDFUnsupported("native snapshot") }
                guard let ink = CGContext(data: nil, width: 48, height: 24, bitsPerComponent: 8, bytesPerRow: 192,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { throw PDFUnsupported("stamp context") }
                ink.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 0.6))
                ink.fillEllipse(in: CGRect(x: 2, y: 3, width: 24, height: 18))
                guard let image = ink.makeImage() else { throw PDFUnsupported("stamp image") }
                let stamp = PDFSnapshotAnnotation(page: 1, name: UUID().uuidString, bounds: box,
                    contents: "签名", author: "Synomancer", modified: nil, opacity: 1,
                    action: .imageStamp(in: box, image: try PDFStampImage(image), signature: true, rotation: 180))
                let signed = try PDFEditingDocument.snapshotting(data, removing: [:], adding: [stamp])
                let stampFile = URL(fileURLWithPath: directory).appendingPathComponent(
                    "signature-" + URL(fileURLWithPath: path).lastPathComponent)
                try signed.write(to: stampFile, options: .withoutOverwriting)
                let verified = try PDFReadingDocument(data: Data(contentsOf: stampFile))
                let signatures = try await verified.annotations(1)
                guard signatures.count == originalMarks.count + 1, signatures.last?.contents == "签名",
                      try await verified.text(1).text == doc.text(1).text else { throw PDFUnsupported("saved signature") }
                let vector = try PDFVectorStamp(name: "Custom", label: "审阅", color: .red)
                let typed = try PDFVectorStamp(name: "Signature", label: "River 陈", rotation: 90, color: .red)
                let stampEditor = try PDFEditingDocument(data: data)
                let geometry = try await doc.geometry(1)
                let area = CGRect(x: geometry.size.width / 2 - 78, y: geometry.size.height / 2 - 20, width: 150, height: 40)
                try await stampEditor.apply([
                    .init(page: 1, action: .vectorStamp(in: area, stamp: vector)),
                    .init(page: 1, action: .vectorStamp(in: area.offsetBy(dx: 0, dy: 48), stamp: typed))
                ], expected: stampEditor.revision)
                let vectorURL = URL(fileURLWithPath: directory).appendingPathComponent(
                    "vector-" + URL(fileURLWithPath: path).lastPathComponent)
                try await stampEditor.save(to: vectorURL, expected: stampEditor.revision)
                let savedVector = try Data(contentsOf: vectorURL)
                let next = try PDFEditingDocument(data: savedVector)
                let before = try await PDFReadingDocument(data: savedVector).annotations(1)
                guard before.suffix(2).map(\.contents) == ["审阅", "River 陈"] else { throw PDFUnsupported("stamp labels") }
                try await next.apply([.init(page: 1, action: .comment(index: before[before.count - 2].id, text: "已审阅"))],
                                     expected: next.revision)
                let changed = await next.data
                let review = try PDFReadingDocument(data: changed)
                guard changed.starts(with: savedVector), try await review.annotations(1).suffix(2).map(\.contents) == ["已审阅", "River 陈"],
                      try await review.text(1).text == doc.text(1).text else { throw PDFUnsupported("updated stamp") }
                try changed.write(to: vectorURL, options: .atomic)
                let label = CGRect(x: area.midX - 40, y: area.minY, width: 110, height: 40)
                let leader = [CGPoint(x: label.minX - 58, y: label.maxY + 12),
                              CGPoint(x: label.minX - 24, y: label.midY), CGPoint(x: label.minX, y: label.midY)]
                let style = try PDFTextBoxStyle(size: 12, ink: .init(.red), paper: .init(.yellow, alpha: 0.4),
                    points: leader, ending: .closed, width: 2, dash: [4, 3])
                let callout = try PDFEditingDocument(data: data)
                try await callout.apply([.init(page: 1, action: .styledText(in: label, text: "说明", style: style))],
                                        expected: callout.revision)
                let calloutURL = URL(fileURLWithPath: directory).appendingPathComponent(
                    "callout-" + URL(fileURLWithPath: path).lastPathComponent)
                try await callout.save(to: calloutURL, expected: callout.revision)
                let initialCallout = try Data(contentsOf: calloutURL)
                let update = try PDFEditingDocument(data: initialCallout)
                guard let oldNote = try await PDFReadingDocument(data: initialCallout).annotations(1).last,
                      oldNote.contents == "说明" else { throw PDFUnsupported("saved callout") }
                try await update.apply([.init(page: 1, action: .move(index: oldNote.id, by: CGSize(width: 5, height: 8)))],
                                       expected: update.revision)
                try await update.apply([.init(page: 1, action: .comment(index: oldNote.id, text: "修改说明\nPage 1"))],
                                       expected: update.revision)
                try await update.save(to: calloutURL, expected: update.revision)
                let checked = try PDFReadingDocument(data: Data(contentsOf: calloutURL))
                guard let changedNote = try await checked.annotations(1).last, changedNote.identifier == oldNote.identifier,
                      changedNote.contents == "修改说明\nPage 1",
                      abs(changedNote.bounds.minX - oldNote.bounds.minX - 5) < 0.00001,
                      abs(changedNote.bounds.minY - oldNote.bounds.minY - 8) < 0.00001,
                      try await checked.text(1).text == doc.text(1).text else { throw PDFUnsupported("updated callout") }
                let outlineFile = URL(fileURLWithPath: directory).appendingPathComponent(
                    "outline-" + URL(fileURLWithPath: path).lastPathComponent)
                let addition = try PDFEditingDocument.editingOutline(data, edit: .add(title: "附录", page: doc.count, after: nil))
                let index = outline.filter { $0.level == 0 }.count
                let renamed = try PDFEditingDocument.editingOutline(addition,
                    edit: .rename(path: [index], expected: "附录", title: "附录（修订）"))
                try renamed.write(to: outlineFile, options: .withoutOverwriting)
                let savedTree = try await PDFReadingDocument(data: Data(contentsOf: outlineFile)).outline()
                guard addition.starts(with: data), renamed.starts(with: addition), savedTree.dropLast().elementsEqual(outline),
                      savedTree.last?.title == "附录（修订）", savedTree.last?.link == .page(doc.count) else {
                    throw PDFUnsupported("outline revision")
                }
                print("verified saved outline and unchanged original entries", outline.count)
                try await verifyLinks(doc, data: data, source: path, output: directory)
                let editor = try PDFEditingDocument(data: data)
                try await verifyCorrection(editor, source: path, output: directory, count: doc.count)
                let page = try await doc.text(hit.start.page)
                let fragment = try await doc.selection(from: hit.start, to: hit.end)[0]
                let old = try await doc.annotations(page.number)
                if doc.count > 1 {
                    let origins = try PDFPageOrigins(data)
                    try await editor.organize(.insertBlank, page: 1, expected: editor.revision)
                    let inserted = try await origins.order(in: editor.data)
                    guard inserted.count == doc.count + 1, inserted[1] == nil, inserted[2] == 2
                    else { throw PDFUnsupported("inserted page anchors") }
                    try await editor.organize(.delete, page: 2, expected: editor.revision)
                    let before = try await doc.text(1)
                    try await editor.organize(.moveLater, page: 1, expected: editor.revision)
                    let order = try await origins.order(in: editor.data)
                    guard order.count == doc.count, order[0] == 2, order[1] == 1
                    else { throw PDFUnsupported("moved page anchors") }
                    let moved = try PDFReadingDocument(data: await editor.data)
                    guard try await moved.text(2).text == before.text else { throw PDFUnsupported("reordered text") }
                    try await editor.organize(.moveEarlier, page: 2, expected: editor.revision)
                }
                let actions: [PDFPageEdit] = [
                    .markup(.highlight, quads: fragment.quads, color: .yellow),
                    .note(at: CGPoint(x: 40, y: 40), text: "初稿", color: .yellow),
                    .ink(paths: [[CGPoint(x: 15, y: 15), CGPoint(x: 70, y: 42)]], width: 2, color: .red),
                    .freeText(in: CGRect(x: 25, y: 85, width: 145, height: 40), text: "注释 PDF", size: 12, color: .red),
                    .ellipse(CGRect(x: 55, y: 66, width: 50, height: 16), width: 1, color: .red),
                    .line(from: CGPoint(x: 30, y: 58), to: CGPoint(x: 108, y: 74), arrow: true, width: 2, color: .red),
                    .polyline(points: [CGPoint(x: 14, y: 50), CGPoint(x: 10, y: 67), CGPoint(x: 36, y: 80)],
                              closed: false, width: 1, color: .red),
                    .polyline(points: [CGPoint(x: 128, y: 20), CGPoint(x: 150, y: 39), CGPoint(x: 132, y: 60)],
                              closed: true, width: 1, color: .red),
                    .link(in: CGRect(x: 20, y: 130, width: 60, height: 18), to: .page(doc.count)),
                    .square(CGRect(x: 25, y: 25, width: 100, height: 40), width: 1, color: .red),
                ]
                try await editor.apply(
                    actions.map { PDFEdit(page: page.number, action: $0) }, expected: editor.revision)
                let initial = try PDFReadingDocument(data: await editor.data)
                let items = try await initial.annotations(page.number)
                guard items.count == old.count + actions.count, items[old.count + 1].contents == "初稿" else {
                    throw PDFUnsupported("initial annotations")
                }
                try await editor.apply(
                    [
                        PDFEdit(page: page.number, action: .comment(index: items[old.count + 1].id, text: "复核 ✓")),
                        PDFEdit(page: page.number, action: .move(index: items[old.count + 2].id,
                                                               by: CGSize(width: 7, height: 9))),
                        PDFEdit(page: page.number, action: .move(index: items[old.count + 5].id,
                                                               by: CGSize(width: 4, height: 3))),
                        PDFEdit(page: page.number, action: .remove(index: items.last!.id)),
                        PDFEdit(page: doc.count, action: .rotate(quarterTurns: 1)),
                    ], expected: editor.revision)
                let dest = URL(fileURLWithPath: directory).appendingPathComponent(
                    URL(fileURLWithPath: path).lastPathComponent)
                guard !FileManager.default.fileExists(atPath: dest.path) else {
                    throw PDFUnsupported("use empty output directory")
                }
                try await editor.save(to: dest, expected: editor.revision)
                let edited = try PDFReadingDocument(data: Data(contentsOf: dest))
                let updated = try await edited.annotations(page.number)
                guard await edited.pageLabels() == labels, try await edited.outline() == outline,
                    updated.count == old.count + actions.count - 1, updated.last?.link == .page(doc.count),
                    updated.dropFirst(old.count + 4).prefix(4).map(\.kind) == ["Circle", "Line", "PolyLine", "Polygon"],
                    updated[old.count + 5].bounds == items[old.count + 5].bounds.offsetBy(dx: 4, dy: 3),
                    updated[old.count + 3].contents == "注释 PDF", updated[old.count + 1].contents == "复核 ✓",
                    updated[old.count + 2].bounds == items[old.count + 2].bounds.offsetBy(dx: 7, dy: 9),
                    try await edited.text(page.number).text == page.text
                else { throw PDFUnsupported("saved edit") }
                print("verified page order and saved annotations", page.number)
            }
            print(
                "pages", doc.count, "textPages", pages, "clusters", clusters, "unmapped", missing, "hits", hits.count,
                "crossPage", crossing != nil)
        }
    }

    static func verifyLinks(_ doc: PDFReadingDocument, data: Data, source: String, output: String) async throws {
        let geometry = try await doc.geometry(1)
        let crop = geometry.userBounds
        let bounds = CGRect(x: crop.midX.rounded(), y: crop.midY.rounded(), width: 24, height: 12)
        let index = try await doc.annotations(1).filter {
            $0.kind == "Link" && $0.bounds == bounds.applying(geometry.userToPage)
        }.count
        let moved = bounds.offsetBy(dx: 6, dy: 4)
        guard let url = URL(string: "https://example.org/saved") else { throw PDFUnsupported("test URL") }
        let added = try PDFEditingDocument.editingLinks(data, regions: [(1, bounds)], target: .web(url), replacing: nil)
        let changed = try PDFEditingDocument.editingLinks(added, regions: [(1, moved)], target: .page(doc.count),
                                                          replacing: (1, bounds, index))
        let file = URL(fileURLWithPath: output).appendingPathComponent("links-" + URL(fileURLWithPath: source).lastPathComponent)
        try changed.write(to: file, options: .withoutOverwriting)
        let saved = try Data(contentsOf: file)
        let reopened = try PDFReadingDocument(data: saved)
        guard saved.starts(with: added), added.starts(with: data), reopened.count == doc.count else {
            throw PDFUnsupported("link revision")
        }
        var count = 0
        for n in 1...doc.count {
            let old = try await doc.annotations(n).filter { $0.kind == "Link" }
            var current = try await reopened.annotations(n).filter { $0.kind == "Link" }
            if n == 1 {
                guard let last = current.popLast(), last.link == .page(doc.count),
                      last.bounds == moved.applying(geometry.userToPage) else {
                    throw PDFUnsupported("new link")
                }
            }
            guard current.map(\.link) == old.map(\.link), current.map(\.bounds) == old.map(\.bounds) else {
                throw PDFUnsupported("authored link changed")
            }
            count += old.count
        }
        print("verified saved link and unchanged original links", count)
    }

    // Use a disposable revision to check a true content-stream edit.
    static func verifyCorrection(_ editor: PDFEditingDocument, source: String, output: String, count: Int) async throws {
        let before = await editor.data
        for number in 1...min(8, count) {
            let runs = try await editor.bodyRuns(page: number)
            let pool = Set(runs.flatMap { $0.text }.filter { $0.isLetter || $0.isNumber }).sorted()
            for run in runs.prefix(8) {
                guard let c = run.text.first, c.isLetter || c.isNumber else { continue }
                let alternatives = pool.filter { $0 != c && ($0.isASCII == c.isASCII) }
                for other in alternatives.prefix(4) {
                    let text = String(other) + run.text.dropFirst()
                    do { try await editor.correct(run, text: text) }
                    catch let e as PDFUnsupported where e.description == "unavailable or different-width glyph" {
                        continue
                    }
                    let url = URL(fileURLWithPath: output).appendingPathComponent(
                        "body-" + URL(fileURLWithPath: source).lastPathComponent)
                    guard !FileManager.default.fileExists(atPath: url.path) else { throw PDFUnsupported("existing copy") }
                    try await editor.save(to: url, expected: editor.revision)
                    let saved = try PDFEditingDocument(data: Data(contentsOf: url))
                    let check = try await saved.bodyRuns(page: number)
                    guard check.indices.contains(run.id), check[run.id].text == text else {
                        throw PDFUnsupported("saved correction")
                    }
                    await editor.undo()
                    guard await editor.data == before else { throw PDFUnsupported("undo correction") }
                    print("verified body correction", number)
                    return
                }
            }
        }
        print("skipped body correction: no compatible glyphs in sample window")
    }
}
