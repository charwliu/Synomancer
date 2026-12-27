import Foundation
import PDFPageProgram

@main struct Check {
    static func main() async throws {
        guard CommandLine.arguments.count > 1 else { throw PDFUnsupported("expected PDF paths") }
        for path in CommandLine.arguments.dropFirst() {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let doc = try PDFReadingDocument(data: data)
            var missing = 0
            var clusters = 0
            var pages = 0
            var previous: PDFReadingPage?
            var crossing: (PDFTextPosition, PDFTextPosition)?
            var term = ""
            for n in 1...doc.count {
                let page = try await doc.text(n)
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
            print(
                "pages", doc.count, "textPages", pages, "clusters", clusters, "unmapped", missing, "hits", hits.count,
                "crossPage", crossing != nil)
        }
    }
}
