import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG

extension PDFReadingDocument {
    /// Look up the text under each markup's QuadPoints, not the whole Rect
    /// (which can include unrelated text on the first and last lines).
    @_spi(PDFRendering) public func markupExcerpts(_ number: Int, displayWidth: CGFloat?,
                                                   slots: Set<Int>) throws -> [Int: String] {
        try markupCoverage(number, displayWidth: displayWidth, slots: slots).excerpts
    }

    /// UTF-16 offsets match PDFReadingLine.range. Preserve disjoint quad hits
    /// so repeated text and partially overlapping annotations remain distinct.
    @_spi(PDFRendering) public func markupCoverage(_ number: Int, displayWidth: CGFloat?, slots: Set<Int>)
        throws -> (excerpts: [Int: String], ranges: [Int: [NSRange]]) {
        guard allowsCopying, !slots.isEmpty else { return ([:], [:]) }
        let source = try source(number)
        guard let array = list(ResourceDict.stored(source.dictionary), "Annots") else { return ([:], [:]) }
        let geometry = try PageGeometry(source)
        let page = try text(number, displayWidth: displayWidth)
        struct Sample {
            let point: Point2D
            let index: Int
        }
        var samples = [Sample]()
        for (index, cluster) in page.clusters.enumerated() {
            for q in cluster.quads where q.visible {
                let center = Point2D(x: (q.topLeft.x + q.bottomRight.x) / 2, y: (q.topLeft.y + q.bottomRight.y) / 2)
                samples.append(Sample(point: center, index: index))
            }
        }
        samples.sort { $0.point.y < $1.point.y }
        var result = [Int: String]()
        var ranges = [Int: [NSRange]]()
        let string = page.text as NSString
        var budget = 2_000_000
        for slot in slots.sorted() where slot >= 0 && slot < resourceCount(array) {
            try Task.checkCancellation()
            var item: ResourceDict?
            guard resourceDictionary(array, slot, &item), let item else { continue }
            let quads = markupQuads(item, geometry: geometry)
            budget -= quads.count
            guard budget > 0 else { break }
            var hits = Set<Int>()
            for quad in quads {
                let box = quad.bounds
                var low = 0, high = samples.count
                while low < high {
                    let mid = (low + high) / 2
                    if samples[mid].point.y < box.origin.y { low = mid + 1 } else { high = mid }
                }
                for sample in samples[low...] {
                    if sample.point.y > box.origin.y + box.size.height { break }
                    budget -= 1
                    if budget < 0 { return (result, ranges) }
                    if quad.contains(sample.point) { hits.insert(sample.index) }
                }
            }
            var excerpt = ""
            var last = -1
            let bytes = page.text.utf8
            var runs = [Range<Int>]()
            for index in hits.sorted() {
                let range = page.clusters[index].utf8
                if let previous = runs.last, previous.upperBound >= range.lowerBound {
                    runs[runs.count - 1] = previous.lowerBound..<max(previous.upperBound, range.upperBound)
                } else { runs.append(range) }
                if excerpt.utf8.count >= 4096 { continue }
                if last >= 0 && last < range.lowerBound { excerpt.append(" ") }
                let begin = bytes.index(bytes.startIndex, offsetBy: range.lowerBound)
                let end = bytes.index(begin, offsetBy: range.count)
                excerpt += String(decoding: bytes[begin..<end], as: UTF8.self)
                last = range.upperBound
            }
            ranges[slot] = runs.compactMap { run in
                let start = bytes.index(bytes.startIndex, offsetBy: run.lowerBound)
                let end = bytes.index(start, offsetBy: run.count)
                let range = NSRange(start..<end, in: page.text)
                guard range.length > 0, range.location < string.length else { return nil }
                return string.rangeOfComposedCharacterSequences(for: range)
            }
            result[slot] = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (result, ranges)
    }
}

/// A convex text markup region. Vertices follow the perimeter with a consistent
/// winding so overlapping regions stay selectable under the nonzero fill rule.
public struct PDFMarkupQuad: Sendable, Equatable {
    public let vertices: [Point2D]
    public let bounds: Rect2D

    private static func cross(_ a: Point2D, _ b: Point2D, _ p: Point2D) -> Double {
        (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
    }

    // In paired-edge order B and D are on the same side of AC.
    static func paired(_ a: Point2D, _ b: Point2D, _ c: Point2D, _ d: Point2D) -> Bool {
        cross(a, c, b).sign == cross(a, c, d).sign
    }

    init?(_ a: Point2D, _ b: Point2D, _ c: Point2D, _ d: Point2D) {
        let paired = Self.paired(a, b, c, d)
        var v = paired ? [a, b, d, c] : [a, b, c, d]
        if Self.cross(a, b, v[2]) < 0 { v.swapAt(1, 3) }
        for i in 0..<4 {
            let area = Self.cross(v[i], v[(i + 1) % 4], v[(i + 2) % 4])
            guard area.isFinite, area > 0 else { return nil }
        }
        let x = min(a.x, b.x, c.x, d.x), y = min(a.y, b.y, c.y, d.y)
        bounds = Rect2D(origin: .init(x: x, y: y),
                        size: .init(width: max(a.x, b.x, c.x, d.x) - x, height: max(a.y, b.y, c.y, d.y) - y))
        vertices = v
    }

    public func contains(_ point: Point2D) -> Bool {
        guard point.x >= bounds.origin.x, point.x <= bounds.origin.x + bounds.size.width,
              point.y >= bounds.origin.y, point.y <= bounds.origin.y + bounds.size.height else { return false }
        for i in 0..<4 where Self.cross(vertices[i], vertices[(i + 1) % 4], point) < 0 { return false }
        return true
    }
}

func markupQuads(_ item: ResourceDict, geometry: PageGeometry) -> [PDFMarkupQuad] {
    guard let points = list(item, "QuadPoints") else { return [] }
    let count = resourceCount(points)
    guard count > 0, count <= 65536, count.isMultiple(of: 8),
          let values = try? numbers(points, count) else { return [] }
    return markupQuads(values, geometry: geometry)
}

func markupQuads(_ values: [Double], geometry: PageGeometry) -> [PDFMarkupQuad] {
    let count = values.count
    guard count.isMultiple(of: 8) else { return [] }
    func point(_ i: Int) throws -> Point2D {
        try GraphicsCG.point(CGPoint(x: values[i], y: values[i + 1]).applying(geometry.userToPage))
    }
    return stride(from: 0, to: count, by: 8).compactMap { i in
        try? PDFMarkupQuad(point(i), point(i + 2), point(i + 4), point(i + 6))
    }
}
