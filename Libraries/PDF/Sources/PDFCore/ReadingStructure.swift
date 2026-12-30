import CoreGraphics
import Foundation
import PDFObjectStore
@_spi(PDFStructure) import PDFCatalogCore

public struct PDFTaggedRun: Sendable {
    public let range: Range<Int>
    public let paragraph: Int
    // Structure tree order spans pages and can differ from physical page order.
    let rank: Int
    public let imageBounds: CGRect?
    /// Whole-element speech text. All runs of the element share a group
    /// within this document revision, including runs on subsequent pages.
    public let alternative: (group: Int, text: String)?
}

struct ReadingStructure {
    typealias Entry = (rank: Int, paragraph: Int, alternative: (group: Int, text: String)?)
    private var references = [PDFStructureOrder.Key: Entry]()

    init(_ document: CGPDFDocument) {
        guard let catalog = document.catalog, let root = dict(catalog, "StructTreeRoot") else { return }
        let tree = PDFStructureOrder.Structure(root: root)
        guard tree.read() else { return }
        for (rank, item) in tree.references.enumerated() {
            references[item.key] = (rank, item.paragraph, item.alternative)
        }
    }

    private struct StoredKey: Hashable {
        let page: PDFObjectReference
        let stream: PDFObjectReference?
        let mcid: Int
    }
    private var stored = [StoredKey: Entry]()

    init(_ document: PDFDocumentRef) {
        guard let root = document.catalog["StructTreeRoot"], let children = root["K"] else { return }
        let roles = root["RoleMap"]
        let paragraphs: Set<String> = [
            "P", "H", "H1", "H2", "H3", "H4", "H5", "H6", "Title", "Caption", "BlockQuote", "LBody", "TD", "TH"
        ]
        var remaining = 100_000, bytes = 8 << 20, nextParagraph = 0
        var alternative: (group: Int, text: String)?
        func allocate() -> Int {
            defer { nextParagraph += 1 }
            return nextParagraph
        }
        func record(_ id: Int, page: PDFObjectReference?, stream: PDFObjectReference?, paragraph: Int?) -> Bool {
            guard let page, id >= 0 else { return false }
            let key = StoredKey(page: page, stream: stream, mcid: id)
            guard stored[key] == nil else { return false }
            stored[key] = (stored.count, paragraph ?? allocate(), alternative)
            return true
        }
        func visit(_ node: PDFObjectRef, page: PDFObjectReference?, paragraph: Int?, depth: Int) -> Bool {
            remaining -= 1
            guard remaining >= 0, depth < 64 else { return false }
            if let id = node.integer { return record(id, page: page, stream: nil, paragraph: paragraph) }
            if let items = node.value.array {
                guard items.count <= remaining else { return false }
                for i in items.indices {
                    guard let child = node[i], visit(child, page: page, paragraph: paragraph, depth: depth + 1) else { return false }
                }
                return true
            }
            guard let fields = node.value.dictionary else { return node.value.raw == Data("null".utf8) }
            let owner = node["Pg"]?.reference ?? page
            switch node["Type"]?.name {
            case "OBJR": return true
            case "MCR":
                let stream = node["Stm"]
                guard let id = node["MCID"]?.integer, fields["Stm"] == nil || stream?.value.isStream == true else { return false }
                return record(id, page: owner, stream: stream?.reference, paragraph: paragraph)
            default: break
            }
            var role = node["S"]?.name ?? ""
            var seen = Set<String>()
            while let mapped = roles?[role]?.name {
                guard seen.count < 64, seen.insert(role).inserted else { return false }
                role = mapped
            }
            let previous = alternative
            defer { alternative = previous }
            if previous == nil {
                for key in ["ActualText", "Alt"] {
                    guard let data = try? node[key]?.stringBytes(limit: min(bytes, 1 << 20)),
                          let text = try? PageSpan.decodePDFString(data) else { continue }
                    bytes -= data.count
                    alternative = (stored.count, text)
                    break
                }
            }
            let group = paragraphs.contains(role) ? allocate() : paragraph
            guard fields["K"] != nil else { return true }
            guard let kids = node["K"] else { return false }
            return visit(kids, page: owner, paragraph: group, depth: depth + 1)
        }
        // An incomplete tree must never reorder just a prefix of the page.
        if !visit(children, page: nil, paragraph: nil, depth: 1) { stored.removeAll() }
    }

    func order(_ page: CGPDFPage, _ engine: Interpreter) -> Order? {
        order(.borrowed(page), engine)
    }

    func order(_ page: ResourcePage, _ engine: Interpreter) -> Order? {
        guard !references.isEmpty || !stored.isEmpty else { return nil }
        var order = Order()
        var seen = Set<Int>()
        for (i, span) in engine.spans.enumerated() where !span.glyphRange.isEmpty || engine.spanImages[i] != nil {
            guard let mcid = span.mcid else { continue }
            let entry: Entry
            switch page {
            case .borrowed(let page):
                guard let id = page.dictionary?.rawValue else { return nil }
                let key = PDFStructureOrder.Key(page: id, stream: engine.spanStreams[i]?.borrowedValue, mcid: mcid)
                guard let found = references[key] else { continue }
                entry = found
            case .stored(let page):
                guard let id = page.dictionary.reference else { return nil }
                let key = StoredKey(page: id, stream: engine.spanStreams[i]?.storedValue?.reference, mcid: mcid)
                guard let found = stored[key] else { continue }
                entry = found
            }
            // Reused Forms cannot be assigned a unique location in the structure tree.
            guard seen.insert(entry.rank).inserted else { return nil }
            if span.glyphRange.isEmpty {
                if let bounds = engine.spanImages[i], entry.alternative != nil {
                    order.images.append((entry, bounds))
                }
            } else { order.items[i] = entry }
        }
        return order.items.isEmpty && order.images.isEmpty ? nil : order
    }

    struct Order {
        var items = [Int: Entry]()
        var images = [(Entry, CGRect)]()

        func runs(in text: String, clusters: [PDFTextCluster], spans: [PageSpan], size: CGSize) throws -> [PDFTaggedRun]? {
            let bytes = Array(text.utf8)
            var active = [Int]()
            var next = 0
            var pieces = [(rank: Int, run: PDFTaggedRun)]()
            var interrupted = false
            for (index, cluster) in clusters.enumerated() {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                let start = cluster.glyphs.lowerBound
                active.removeAll { spans[$0].glyphRange.upperBound <= start }
                while next < spans.count, spans[next].glyphRange.lowerBound <= start {
                    if spans[next].glyphRange.contains(start) { active.append(next) }
                    next += 1
                }
                // Never split a ligature, ActualText replacement or combining cluster between owners.
                guard active.allSatisfy({ spans[$0].glyphRange.upperBound >= cluster.glyphs.upperBound }),
                      next == spans.count || spans[next].glyphRange.lowerBound >= cluster.glyphs.upperBound
                else { return nil }
                if active.contains(where: { spans[$0].tag == "Artifact" }) {
                    interrupted = true
                    continue
                }
                guard let owner = active.last(where: { spans[$0].mcid != nil }), let item = items[owner] else {
                    if String(decoding: bytes[cluster.utf8], as: UTF8.self).allSatisfy(\.isWhitespace) { continue }
                    return nil
                }
                var first = cluster.utf16.lowerBound
                if !interrupted, let last = pieces.last, last.rank == item.rank {
                    first = last.run.range.lowerBound
                    pieces.removeLast()
                }
                interrupted = false
                pieces.append((item.rank, PDFTaggedRun(range: first..<cluster.utf16.upperBound, paragraph: item.paragraph, rank: item.rank, imageBounds: nil,
                                                       alternative: item.alternative)))
            }
            let crop = CGRect(origin: .zero, size: size)
            for (entry, bounds) in images {
                let visible = bounds.intersection(crop)
                guard !visible.isEmpty else { continue }
                pieces.append((entry.rank, PDFTaggedRun(range: 0..<0, paragraph: entry.paragraph, rank: entry.rank,
                                                        imageBounds: visible, alternative: entry.alternative)))
            }
            return pieces.sorted { ($0.rank, $0.run.range.lowerBound) < ($1.rank, $1.run.range.lowerBound) }.map(\.run)
        }
    }
}
