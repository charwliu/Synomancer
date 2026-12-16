import Foundation
import PDFKit

@main
struct TranslationStructureTests {
    static func reject<T>(_ body: () throws -> T) {
        do { _ = try body(); fatalError("Unexpected acceptance") } catch {}
    }

    private static func checkPDF(_ input: URL, root: URL, compiler: BookTeX.Compiler) async throws {
        let rows = try JSONDecoder().decode([BookTranslation.Block].self, from: Data(contentsOf: input))
        let mac = try BookTranslationStore(url: root.appending(path: "pdf-mac.sqlite"))
        let pad = try BookTranslationStore(url: root.appending(path: "pdf-pad.sqlite"))
        func configuration(_ model: String) -> BookTranslation.Configuration {
            .init(book: "test-pdf", generation: 1, revision: "pdf", model: model,
                  glossary: "", template: "pdf-layout-v1")
        }
        let source = try await mac.start(config: configuration("fixture"), title: "图文定位", blocks: rows, action: UUID())
        let receiver = try await pad.start(config: configuration(TranslationTransfer.receiver),
                                           title: "图文定位", blocks: rows, action: UUID())
        var current = try await mac.begin(source)
        for row in rows {
            let text = row.structure?.kind == .caption ? "图 1 示例" : "试验 42"
            let reply = row.fixed ? "" : #"{"id":\#(row.id),"translation":"\#(text)"}"#
            current = try await mac.commit(current, blockID: row.id, output: reply, truncated: false)
        }
        let packet = try await mac.transfer(current)
        var moved = rows
        moved[1].structure?.pdfRegion?.origin.x += 0.000001
        try packet.verify(receiver.config, rows: moved)
        moved[1].structure?.pdfRegion?.origin.x += 10
        reject { try packet.verify(receiver.config, rows: moved) }
        let received = try await pad.receive(packet, for: receiver)
        let draft = try await pad.draft(received)
        precondition(draft[1].translation == nil && draft[1].structure?.png != nil)
        let dir = try BookTranslationExport.publish(received, blocks: draft, parent: root, catalog: .init(units: 2))
        let tex = try String(contentsOf: dir.appending(path: "unit-1.tex"), encoding: .utf8)
        precondition(tex.contains(" pdf=") && tex.contains(#"\hyperlink{block1}{原图}"#))
        let request = BookTeX.Request(id: UUID(), compiler: compiler, input: try .load(dir))
        let result = try TeXRunner().compile(request)
        let pdf = try BookTeXPublication.validate(result, job: request)
        let document = PDFDocument(data: pdf)!
        let target = (0..<document.pageCount).compactMap { document.page(at: $0) }.first {
            $0.string?.contains("示例") == true
        }!
        precondition(target.annotations.contains { link in
            let point = (link.action as? PDFActionGoTo)?.destination ?? link.destination
            return point?.page === target && point!.point.y > link.bounds.midY
        })
        let published = try BookTeXPublication.publish(result, job: request, directory: dir) { true }
        print("PASS PDF region binding, fixed illustration, caption and compiled return link", published.path)
    }

    static func main() async throws {
        let args = CommandLine.arguments
        let input = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        let rows = try JSONDecoder().decode([BookTranslation.Block].self, from: input)
        let root = URL(fileURLWithPath: args[2])
        let mac = try BookTranslationStore(url: root.appending(path: "mac.sqlite"))
        let pad = try BookTranslationStore(url: root.appending(path: "pad.sqlite"))
        func config(_ model: String) -> BookTranslation.Configuration {
            .init(book: "test", generation: 1, revision: "fixture", model: model, glossary: "", template: "linked-v3")
        }
        let job = try await mac.start(config: config("test"), title: "图文测试", blocks: rows, action: UUID())
        let receiver = try await pad.start(config: config(TranslationTransfer.receiver), title: "图文测试", blocks: rows, action: UUID())
        var active = try await mac.begin(job)
        let translations = ["Title":"标题", "First line.":"第一段。", "Caption":"示例图", "Before":"代入", "after.":"求值。",
                            "Second line.":"第二段。", "Note":"注释", "Cell":"单元格", "Third line.":"第三段。"]
        while active.phase == .running {
            let block = try await mac.next(active)
            let extra = ["📖 See part, 1.": "参见后文，1。", "Broken web": "链接待核对", "Detail": "补充说明"]
            let text = translations[block.source] ?? extra[block.source] ?? block.source
            let answer = block.fixed ? "" : #"{"id":\#(block.id),"translation":"\#(text)"}"#
            active = try await mac.commit(active, blockID: block.id, output: answer, truncated: false)
        }
        let packet = try await mac.transfer(active)
        var changed = rows
        let index = changed.firstIndex { $0.structure?.formula != nil }!
        changed[index].structure?.formula = .atom(#"\input{unsafe}"#)
        reject { try packet.verify(receiver.config, rows: changed) }
        let origin = rows.firstIndex { $0.structure?.references?.count == 2 }!
        changed = rows
        changed[origin].structure?.references = nil
        reject { try packet.verify(receiver.config, rows: changed) }
        let received = try await pad.receive(packet, for: receiver)
        precondition(received.issues == 4)
        let draft = try await pad.draft(received)
        struct CatalogFixture: Decodable {
            let units: Int
            let entries: Int
            let unresolved: [String]
        }
        let contents = URL(fileURLWithPath: args[1] + ".catalog")
        var catalog: BookTranslation.Catalog?
        if FileManager.default.fileExists(atPath: contents.path) {
            let source = try JSONDecoder().decode(CatalogFixture.self, from: Data(contentsOf: contents))
            catalog = .init(units: source.units, entries: source.entries, unresolved: source.unresolved)
        }
        let dir = try BookTranslationExport.publish(received, blocks: draft, parent: root, catalog: catalog)
        let tex = try String(contentsOf: dir.appending(path: "unit-1.tex"), encoding: .utf8)
        precondition(tex.contains(#"\frac{x}{2}"#) && tex.contains(#"\includegraphics"#))
        precondition(tex.contains(#"\begin{longtable}"#))
        precondition(tex.contains(#"\subsection*{标题}"#) && tex.contains("示例图"))
        let refs = draft[origin].structure!.references!
        let second = try String(contentsOf: dir.appending(path: "unit-2.tex"), encoding: .utf8)
        precondition(tex.contains("\\footnote{\\hyperlink{block\(refs[1].target)}{原注} 补充说明}"))
        for ref in refs {
            precondition(tex.contains("\\hyperlink{block\(ref.target)}"))
            precondition(second.contains("\\hypertarget{block\(ref.target)}"))
        }
        precondition(!tex.contains("example.org"))
        var corrupt = draft
        corrupt[origin].structure?.references = [.init(target: draft.count, footnote: true)]
        reject { try BookTranslationExport.publish(received, blocks: corrupt, parent: root) }
        print("PASS anchored references, footnote export and tampered target rejection")
        var hostile = draft
        hostile[index].structure?.formula = .atom(#"\input{unsafe} % # $ & ~ ^ _"#)
        reject { try BookTranslationExport.publish(received, blocks: hostile, parent: root) }
        var synthetic = received
        synthetic.sourceHash = nil
        let escaped = try BookTranslationExport.publish(synthetic, blocks: hostile, parent: root)
        let literal = try String(contentsOf: escaped.appending(path: "unit-1.tex"), encoding: .utf8)
        precondition(!literal.contains(#"\input{unsafe}"#) && literal.contains(#"\textbackslash{}"#))
        print("PASS structure, checkpoint, transfer, formula binding, missing images and escaping")
        let snapshot = try BookTeX.Input.load(dir)
        let packetData = try JSONEncoder().encode(packet)
        let encoded = String(decoding: packetData, as: UTF8.self)
        precondition(!encoded.contains("iVBOR") && !encoded.contains("Test image"))
        let review = try String(contentsOf: dir.appending(path: "review.txt"), encoding: .utf8)
        let manifest = try String(contentsOf: dir.appending(path: "coverage.txt"), encoding: .utf8)
        precondition(manifest.split(separator: "\n").count == draft.count + 1)
        precondition(manifest.contains(refs.map { String($0.target + 1) }.joined(separator: ",")))
        if catalog != nil {
            precondition(review.contains("3 个目录目标") && review.contains("Bad anchor"))
            print("PASS catalog to review report and manifest reference targets")
        }
        precondition(review.contains("表格") && review.contains("插图缺失") && review.contains("注释"))
        precondition(rows[index].structure?.paragraph == rows[index - 1].structure?.paragraph)
        precondition(rows[index].structure?.paragraph == rows[index + 1].structure?.paragraph)
        let asset = snapshot.files.keys.first(where: BookTeX.Input.asset)!
        let file = dir.appending(path: asset)
        let png = snapshot.files[asset]!
        let main = snapshot.files["main.tex"]!
        for path in ["../image.png", "assets/../image.png", "assets/figure-0.png", "assets/figure-1.svg"] {
            reject { try BookTeX.Input(files: ["main.tex": main, path: png]) }
        }
        reject { try BookTeX.Input(files: ["main.tex": main, asset: Data("invalid".utf8)]) }
        var oversized = png
        oversized[16] = 1
        reject { try BookTeX.Input(files: ["main.tex": main, asset: oversized]) }
        let jobID = UUID()
        let compiler = try TeXRunner.register("/Library/TeX/texbin/xelatex")
        let pdfFixture = URL(fileURLWithPath: args[1] + ".pdf-blocks")
        if FileManager.default.fileExists(atPath: pdfFixture.path) {
            try await checkPDF(pdfFixture, root: root, compiler: compiler)
        }
        var expressions = hostile
        expressions[index].structure?.formula = .group([
            .atom(#"\input{unsafe} % # $ & ~ ^ _"#), .space,
            .radical(.atom("x"), .atom("3")), .overline(.atom("y")),
            .script(.atom("x"), .atom("1"), .atom("2")),
            .limits(.atom("∑"), .atom("0"), .atom("n")),
            .matrix([Array(repeating: .atom("x"), count: 11)]),
            .matrix([[.atom("1"), .atom("2")],[.atom("3"), .atom("4")]])
        ])
        let mathDir = try BookTranslationExport.publish(synthetic, blocks: expressions, parent: root)
        let mathJob = BookTeX.Request(id: UUID(), compiler: compiler, input: try .load(mathDir))
        let mathResult = try TeXRunner().compile(mathJob)
        if mathResult.error != nil { FileHandle.standardError.write(Data(mathResult.log.suffix(1600).utf8)) }
        _ = try BookTeXPublication.validate(mathResult, job: mathJob)
        print("PASS literal command text, radical, overline, scripts, limits and matrix")
        let request = BookTeX.Request(id: jobID, compiler: compiler, input: snapshot)
        let result = try TeXRunner().compile(request)
        if result.error != nil { FileHandle.standardError.write(Data(result.log.suffix(1600).utf8)) }
        let pdf = try BookTeXPublication.validate(result, job: request)
        let document = PDFDocument(data: pdf)!
        precondition(document.pageCount >= 3)
        var destinations = Set<CGFloat>()
        for i in 0..<document.pageCount {
            let page = document.page(at: i)!
            for annotation in page.annotations {
                let destination = (annotation.action as? PDFActionGoTo)?.destination ?? annotation.destination
                if let target = destination?.page, document.index(for: target) > i,
                   target.string?.contains("补充说明") == true, page.string?.contains("参见后文") == true {
                    destinations.insert(destination!.point.y)
                }
            }
        }
        precondition(destinations.count == 2)
        print("PASS PDFKit resolved references to the later page")
        let fm = FileManager.default
        let copy = root.appending(path: "copy.png")
        try fm.moveItem(at: file, to: copy)
        reject { try BookTeXPublication.publish(result, job: request, directory: dir) { true } }
        try fm.createSymbolicLink(at: file, withDestinationURL: copy)
        reject { try BookTeX.Input.load(dir) }
        try fm.removeItem(at: file)
        try fm.linkItem(at: copy, to: file)
        reject { try BookTeX.Input.load(dir) }
        try fm.removeItem(at: file)
        try fm.moveItem(at: copy, to: file)
        let assets = dir.appending(path: "assets")
        let moved = root.appending(path: "moved")
        try fm.moveItem(at: assets, to: moved)
        try fm.createSymbolicLink(at: assets, withDestinationURL: moved)
        reject { try BookTeX.Input.load(dir) }
        try fm.removeItem(at: assets)
        try fm.moveItem(at: moved, to: assets)
        let output = try BookTeXPublication.publish(result, job: request, directory: dir) { true }
        print("PASS compiled A4, asset digest and file/directory link protection", output.path)
    }
}
