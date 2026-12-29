import CoreGraphics
import Foundation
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

    func order(_ page: CGPDFPage, _ engine: Interpreter) -> Order? {
        guard !references.isEmpty, let id = page.dictionary?.rawValue else { return nil }
        var order = Order()
        var seen = Set<Int>()
        for (i, span) in engine.spans.enumerated() where !span.glyphRange.isEmpty || engine.spanImages[i] != nil {
            guard let mcid = span.mcid else { continue }
            let key = PDFStructureOrder.Key(page: id, stream: engine.spanStreams[i], mcid: mcid)
            guard let entry = references[key] else { continue }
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
            var next = 0, cursor = 0, offset = 0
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
                offset += String(decoding: bytes[cursor..<cluster.utf8.lowerBound], as: UTF8.self).utf16.count
                let raw = String(decoding: bytes[cluster.utf8], as: UTF8.self)
                let lower = offset
                offset += raw.utf16.count
                cursor = cluster.utf8.upperBound
                // Never split a ligature, ActualText replacement or combining cluster between owners.
                guard active.allSatisfy({ spans[$0].glyphRange.upperBound >= cluster.glyphs.upperBound }),
                      next == spans.count || spans[next].glyphRange.lowerBound >= cluster.glyphs.upperBound
                else { return nil }
                if active.contains(where: { spans[$0].tag == "Artifact" }) {
                    interrupted = true
                    continue
                }
                guard let owner = active.last(where: { spans[$0].mcid != nil }), let item = items[owner] else {
                    if raw.allSatisfy(\.isWhitespace) { continue }
                    return nil
                }
                var first = lower
                if !interrupted, let last = pieces.last, last.rank == item.rank {
                    first = last.run.range.lowerBound
                    pieces.removeLast()
                }
                interrupted = false
                pieces.append((item.rank, PDFTaggedRun(range: first..<offset, paragraph: item.paragraph, rank: item.rank, imageBounds: nil,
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
