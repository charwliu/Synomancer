import SwiftUI
@_spi(Reader) import EBookRenderer
@_spi(Reader) import EBookSystemRenderer
@_spi(Reader) import EBookMVGRenderer

/// On-device inspection without an attached XCTest session.
@main struct PBRTReview: App {
    @State private var pages: [String] = []
    @State private var backend = "Metal"
    @State private var message = "正在排版…"
    private let folder = URL.cachesDirectory.appending(path: "PBRTReview")

    var body: some SwiftUI.Scene {
        WindowGroup {
            if pages.isEmpty {
                Text(message).task {
                    do { try await capture() }
                    catch { message = String(describing: error) }
                }
            } else {
                VStack {
                    Picker("绘制", selection: $backend) {
                        Text("Metal").tag("Metal")
                        Text("Core Graphics").tag("System")
                    }.pickerStyle(.segmented).frame(maxWidth: 350)
                    TabView {
                        ForEach(pages, id: \.self) { name in
                            if let image = UIImage(contentsOfFile: file(name, backend).path) {
                                Image(uiImage: image).resizable().scaledToFit()
                            }
                        }
                    }.tabViewStyle(.page)
                }
            }
        }
    }

    private func file(_ name: String, _ backend: String) -> URL {
        folder.appending(path: "\(name)-\(backend).png")
    }

    @MainActor private func capture() async throws {
        guard let url = Bundle.main.url(forResource: "PBRT4", withExtension: "epub", subdirectory: "Fixtures")
        else { throw CocoaError(.fileReadNoSuchFile) }
        let book = try FileLayoutBook(source: .archive(Archive(file: url)),
                                      paths: ["OEBPS/part001.xhtml", "OEBPS/chapter001.xhtml"])
        let config = EBookLayout.Configuration(viewport: .init(width: 910, height: 1244), appearance: .init(columns: .single))
        let opening = try EBookLayout(package: book, chapter: book.chapter(at: 0), configuration: config)
        let chapter = try book.chapter(at: 1)
        let body = try EBookLayout(package: book, chapter: chapter, configuration: config)
        let source = chapter.text.string as NSString
        let tables = body.pages.flatMap { $0.inlineTables + [$0.table].compactMap { $0 } }
        guard let box = opening.flowBoxFragments(onPage: 0).first,
              let table = tables.first(where: { source.substring(with: NSRange($0.fragment.source)).contains("dielectric = true;") }),
              let cell = table.fragment.cells.first, let first = cell.lines.first, let last = cell.lines.last,
              let code = body.pageIndex(forLogicalOffset: table.fragment.source.lowerBound)
        else { throw CocoaError(.fileReadCorruptFile) }
        func locate(_ word: String) throws -> (page: Int, x: Double) {
            let offset = source.range(of: word).location
            guard offset != NSNotFound, let page = body.pageIndex(forLogicalOffset: offset),
                  let rect = body.selectionRects(for: offset..<(offset + 1), onPage: page).first
            else { throw CocoaError(.fileReadCorruptFile) }
            return (page, rect.minX)
        }
        let nested = try locate("〈Swap")
        let condition = try locate("if (x < y)")
        let metrics = ["width": box.rect.width, "height": box.rect.height,
                       "padding": first.baseline.x - cell.rect.minX, "cellIndent": last.baseline.x - first.baseline.x,
                       "bodyIndent": try condition.x - locate("void complexFunc(").x,
                       "nestedIndent": nested.x - condition.x]
        var samples = [("opening", opening, 0), ("code", body, code)]
        if nested.page != code { samples.append(("nested", body, nested.page)) }
        let engine = try EBookMetalPageRenderer.makeDefault()
        let system = SystemPageRenderer()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, layout, index) in samples {
            guard let snapshot = try EBookTextPageSnapshot(.init(layout: layout, index: index), pixelsPerPoint: 2)
            else { throw CocoaError(.fileReadCorruptFile) }
            let images = [("System", try system.render(snapshot)), ("Metal", try await engine.render(snapshot))]
            for (backend, image) in images {
                guard let data = UIImage(cgImage: image).pngData() else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: file(name, backend), options: .atomic)
            }
        }
        try JSONEncoder().encode(metrics).write(to: folder.appending(path: "metrics.json"), options: .atomic)
        pages = samples.map { $0.0 }
    }
}
