import CoreGraphics
import Foundation
import struct GraphicsCore.Point2D
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum PDFSelectionGranularity: UInt, Sendable {
    case character, word, line
}

public final class PDFSelection: NSObject, NSCopying {
    struct Part {
        let page: PDFPage
        let range: NSRange
    }
    private var storedParts: [Part]
    private var pageOrderVersion: UInt64
    private(set) var parts: [Part] {
        get {
            if let document, document.pageOrderVersion != pageOrderVersion {
                storedParts.removeAll { $0.page.document !== document }
                storedParts.sort { $0.page.index < $1.page.index }
                pageOrderVersion = document.pageOrderVersion
            }
            return storedParts
        }
        set { storedParts = newValue }
    }
    private(set) weak var document: PDFDocument?
    public var color: PDFAnnotationColor?

    public init(document: PDFDocument) {
        self.document = document
        storedParts = []
        pageOrderVersion = document.pageOrderVersion
    }

    init(_ parts: [Part]) {
        storedParts = parts
        document = parts.first?.page.document
        pageOrderVersion = parts.first?.page.document?.pageOrderVersion ?? 0
    }

    public func copy(with zone: NSZone? = nil) -> Any {
        let result = PDFSelection(parts)
        result.document = document
        result.color = color
        return result
    }

    public func add(_ selection: PDFSelection) { add([selection]) }

    public func add(_ selections: [PDFSelection]) {
        guard let document else { return }
        var combined = parts
        for selection in selections where selection.document === document {
            combined.append(contentsOf: selection.parts)
        }
        normalize(combined)
    }

    private func normalize(_ input: [Part]) {
        let sorted = input.sorted { ($0.page.index, $0.range.location) < ($1.page.index, $1.range.location) }
        var merged = [Part]()
        for item in sorted {
            if let last = merged.last, last.page === item.page, NSMaxRange(last.range) >= item.range.location {
                merged[merged.count - 1] = Part(page: item.page, range: NSUnionRange(last.range, item.range))
            } else {
                merged.append(item)
            }
        }
        parts = merged
    }

    public func extend(atStart count: Int) { resize(count, start: true) }
    public func extend(atEnd count: Int) { resize(count, start: false) }

    private func resize(_ count: Int, start: Bool) {
        guard count != 0, let endpoint = start ? parts.first : parts.last else { return }
        if count < 0 {
            // Consume selected units only, skipping gaps between disjoint ranges.
            var remaining = count.magnitude
            var kept = [Part]()
            for i in parts.indices {
                let part = parts[start ? i : parts.count - 1 - i]
                let n = Int(min(remaining, UInt(part.range.length)))
                remaining -= UInt(n)
                if n < part.range.length {
                    let lower = part.range.location + (start ? n : 0)
                    kept.append(Part(page: part.page, range: NSRange(location: lower, length: part.range.length - n)))
                }
            }
            parts = start ? kept : Array(kept.reversed())
            return
        }
        guard let document else { return }
        var index = endpoint.page.index
        var remaining = count
        var expanded = parts
        while remaining > 0, (0..<document.pageCount).contains(index) {
            guard let page = document.page(at: index), let text = page.string else { return }
            let length = text.utf16.count
            let boundary = page === endpoint.page
                ? (start ? endpoint.range.location : NSMaxRange(endpoint.range))
                : (start ? length : 0)
            let n = min(remaining, start ? boundary : length - boundary)
            if n > 0 {
                expanded.append(Part(page: page, range: NSRange(location: start ? boundary - n : boundary, length: n)))
                remaining -= n
            }
            index += start ? -1 : 1
        }
        normalize(expanded)
    }

    public func extendForLineBoundaries() {
        var expanded = [Part]()
        for part in parts {
            guard let lines = try? part.page.lines() else { return }
            var range = part.range
            for line in lines where NSIntersectionRange(part.range, NSRange(line.range)).length > 0 {
                range = NSUnionRange(range, NSRange(line.range))
            }
            expanded.append(Part(page: part.page, range: range))
        }
        normalize(expanded)
    }

    public var pages: [PDFPage] {
        var seen = Set<ObjectIdentifier>()
        return parts.compactMap { seen.insert(ObjectIdentifier($0.page)).inserted ? $0.page : nil }
    }

    public var string: String? { text(pageSeparator: "\n") }

    private func text(pageSeparator: String) -> String? {
        guard !parts.isEmpty else { return nil }
        var result = ""
        var previous: PDFPage?
        var source: NSString?
        for part in parts {
            if previous !== part.page {
                if previous != nil { result.append(pageSeparator) }
                previous = part.page
                source = part.page.string as NSString?
            }
            guard let source else { return nil }
            result += source.substring(with: part.range)
        }
        return result
    }

    public var attributedString: NSAttributedString? {
        guard !parts.isEmpty else { return nil }
        let result = NSMutableAttributedString(string: "")
        var previous: PDFPage?
        var source: NSAttributedString?
        for part in parts {
            if previous !== part.page {
                if previous != nil { result.append(NSAttributedString(string: "\u{0C}")) }
                previous = part.page
                source = part.page.attributedString
            }
            guard let source, NSMaxRange(part.range) <= source.length else { return nil }
            result.append(source.attributedSubstring(from: part.range))
        }
        return result
    }

    public func numberOfTextRanges(on page: PDFPage) -> Int {
        parts.filter { $0.page === page }.count
    }

    public func range(at index: Int, on page: PDFPage) -> NSRange {
        let local = parts.filter { $0.page === page }
        guard local.indices.contains(index) else { return NSRange(location: NSNotFound, length: 0) }
        return local[index].range
    }

    public func bounds(for page: PDFPage) -> CGRect {
        var box = CGRect.null
        for part in parts where part.page === page {
            box = box.union(page.box(for: part.range))
        }
        return box.isNull ? .zero : box
    }

    /// Return only this page's selected bands in unrotated PDF user space.
    /// Disjoint ranges must not paint over the gap, even on a single line.
    @_spi(PDFRendering) public func highlightQuads(on page: PDFPage) -> [PDFMarkupQuad] {
        let ranges = parts.filter { $0.page === page }.map(\.range)
        guard !ranges.isEmpty, let text = try? page.readingPage(),
              let inverse = try? page.reader.geometry(page.index + 1).userToPage.inverted() else { return [] }
        var result = [PDFMarkupQuad]()
        var selected = [PDFTextQuad]()
        var index = 0
        func user(_ point: CGPoint) -> Point2D {
            let p = point.applying(inverse)
            return Point2D(x: p.x, y: p.y)
        }
        func flush() {
            for band in PDFTextQuad.bands(selected) {
                if let quad = PDFMarkupQuad(user(band.topLeft), user(band.topRight),
                                            user(band.bottomRight), user(band.bottomLeft)) {
                    result.append(quad)
                }
            }
            selected.removeAll(keepingCapacity: true)
        }
        text.visitClusters { span, cluster in
            while index < ranges.count && NSMaxRange(ranges[index]) <= span.location {
                flush()
                index += 1
            }
            guard index < ranges.count else { return false }
            if ranges[index].location < NSMaxRange(span) { selected += cluster.quads }
            return true
        }
        flush()
        return result
    }

    public func draw(for page: PDFPage, active: Bool) {
        draw(for: page, with: .cropBox, active: active)
    }

    public func draw(for page: PDFPage, with box: PDFDisplayBox, active: Bool) {
        #if os(macOS)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let fill = color ?? (active ? NSColor.selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor)
        #else
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let fill = color ?? (active ? UIColor.systemBlue : .systemGray).withAlphaComponent(0.3)
        #endif
        let bounds = page.bounds(for: box)
        let quads = highlightQuads(on: page)
        guard !quads.isEmpty else { return }
        let path = CGMutablePath()
        for quad in quads {
            path.addLines(between: quad.vertices.map { CGPoint(x: $0.x, y: $0.y) })
            path.closeSubpath()
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        context.clip(to: bounds)
        context.setFillColor(fill.cgColor)
        context.addPath(path)
        context.fillPath()
    }

    public func selectionsByLine() -> [PDFSelection] {
        var result = [PDFSelection]()
        for part in parts {
            guard let lines = try? part.page.lines() else { continue }
            for line in lines {
                let overlap = NSIntersectionRange(part.range, NSRange(line.range))
                if overlap.length > 0, let selection = part.page.selection(for: overlap) {
                    selection.color = color
                    result.append(selection)
                }
            }
        }
        return result
    }
}

extension PDFReadingPage {
    /// Traverse the UTF-8 cluster index and UTF-16 selection offsets together.
    fileprivate func visitClusters(_ visit: (NSRange, PDFTextCluster) -> Bool) {
        let bytes = Array(text.utf8)
        var position = 0
        var cursor = 0
        for cluster in clusters {
            position += String(decoding: bytes[cursor..<cluster.utf8.lowerBound], as: UTF8.self).utf16.count
            let length = String(decoding: bytes[cluster.utf8], as: UTF8.self).utf16.count
            guard visit(NSRange(location: position, length: length), cluster) else { return }
            position += length
            cursor = cluster.utf8.upperBound
        }
    }
}

extension PDFPage {
    func lines() throws -> [PDFReadingLine] {
        try readingPage().lines(geometry: reader.geometry(index + 1))
    }

    func forEachCluster(_ visit: (NSRange, CGRect) -> Void) {
        guard let page = try? readingPage(), let geometry = try? reader.geometry(index + 1) else { return }
        let inverse = geometry.userToPage.inverted()
        page.visitClusters { range, cluster in
            var bounds = CGRect.null
            for quad in cluster.quads {
                for p in quad.points {
                    bounds = bounds.union(CGRect(origin: p.applying(inverse), size: .zero))
                }
            }
            visit(range, bounds)
            return true
        }
    }

    fileprivate func box(for range: NSRange) -> CGRect {
        var result = CGRect.null
        forEachCluster { span, box in
            if NSIntersectionRange(span, range).length > 0 { result = result.union(box) }
        }
        return result
    }

    public func characterBounds(at position: Int) -> CGRect {
        guard position >= 0, position < numberOfCharacters else { return .zero }
        let result = box(for: NSRange(location: position, length: 1))
        return result.isNull ? .zero : result
    }

    public func characterIndex(at point: CGPoint) -> Int {
        clusterRange(at: point)?.location ?? NSNotFound
    }

    // Exact hits cover a whole cluster. A drag in the margin instead returns
    // the nearest insertion boundary, without changing characterIndex(at:).
    func clusterRange(at point: CGPoint, snapping: Bool = false) -> NSRange? {
        guard point.x.isFinite, point.y.isFinite, let text = try? readingPage(),
              let map = try? reader.geometry(index + 1).userToPage else { return nil }
        let p = point.applying(map)
        var result: NSRange?
        var best = (1, CGFloat.infinity)
        text.visitClusters { range, cluster in
            for quad in cluster.quads {
                let distance = quad.distance(to: p)
                if distance == 0 {
                    result = range
                    return false
                }
                guard snapping else { continue }
                // Prefer a glyph on the drag's line over a closer glyph from
                // another line. Use the actual baseline, including vertical text.
                let a = quad.topLeft, b = quad.topRight, c = quad.bottomLeft
                let dx = b.x - a.x, dy = b.y - a.y
                let cross = dx * (c.y - a.y) - dy * (c.x - a.x)
                guard abs(cross) > 1e-10 else { continue }
                let across = (dx * (p.y - a.y) - dy * (p.x - a.x)) / cross
                let rank = ((0...1).contains(across) ? 0 : 1, distance)
                guard rank < best else { continue }
                best = rank
                let along = ((p.x - a.x) * (c.y - a.y) - (p.y - a.y) * (c.x - a.x)) / cross
                let index = along < 0.5 ? range.location : NSMaxRange(range)
                result = NSRange(location: index, length: 0)
            }
            return true
        }
        if snapping && text.text.isEmpty { return NSRange(location: 0, length: 0) }
        return result
    }

    public func selection(from start: CGPoint, to end: CGPoint) -> PDFSelection? {
        guard let a = clusterRange(at: start, snapping: true),
              let b = clusterRange(at: end, snapping: true) else { return nil }
        return selection(for: NSUnionRange(a, b))
    }

    func selectionEndpoint(at point: CGPoint, granularity: PDFSelectionGranularity) -> NSRange? {
        guard let span = clusterRange(at: point, snapping: true) else { return nil }
        guard span.length > 0 else { return span }
        switch granularity {
        case .character:
            return span
        case .word:
            return selectionForWord(at: point)?.parts.first?.range ?? span
        case .line:
            guard let lines = try? lines() else { return nil }
            return lines.first { NSIntersectionRange(NSRange($0.range), span).length > 0 }
                .map { NSUnionRange(NSRange($0.range), span) } ?? span
        }
    }

    public func selection(for range: NSRange) -> PDFSelection? {
        let count = numberOfCharacters
        guard range.location >= 0, range.location < count, range.length > 0,
              range.length <= count - range.location else { return nil }
        return PDFSelection([.init(page: self, range: range)])
    }

    public func selection(for rect: CGRect) -> PDFSelection? {
        guard !rect.isEmpty else { return nil }
        var parts = [PDFSelection.Part]()
        var pending: NSRange?
        forEachCluster { range, bounds in
            if rect.intersects(bounds) {
                pending = pending.map { NSUnionRange($0, range) } ?? range
            } else if let selected = pending {
                parts.append(.init(page: self, range: selected))
                pending = nil
            }
        }
        if let pending { parts.append(.init(page: self, range: pending)) }
        return parts.isEmpty ? nil : PDFSelection(parts)
    }

    public func selectionForLine(at point: CGPoint) -> PDFSelection? {
        guard let line = try? lines().first(where: { $0.bounds.contains(point) }) else { return nil }
        return selection(for: NSRange(line.range))
    }

    public func selectionForWord(at point: CGPoint) -> PDFSelection? {
        guard let page = try? readingPage(), let map = try? reader.geometry(index + 1).userToPage,
              let position = page.position(at: point.applying(map), tolerance: 0),
              let fragment = try? reader.word(at: position) else { return nil }
        let prefix = String(decoding: page.text.utf8.prefix(fragment.utf8.lowerBound), as: UTF8.self)
        return selection(for: NSRange(location: prefix.utf16.count, length: fragment.text.utf16.count))
    }
}

/// Selection ranges use UTF-16 offsets. The reading engine already maps structure
/// elements to those offsets, including nested Forms and ActualText replacements.
@_spi(PDFRendering) public enum PDFTaggedSelection {
    public struct Passage {
        public fileprivate(set) var text: String
        public fileprivate(set) var ranges: [(page: Int, range: Range<Int>)]
    }

    public struct Content {
        public let passages: [Passage]
        public let first: (page: Int, offset: Int)
        public var text: String { passages.map(\.text).joined(separator: "\n") }
    }

    private struct Piece {
        let page: Int
        let run: PDFTaggedRun
        let range: Range<Int>
        let source: NSString
    }

    private static func pieces(_ selection: PDFSelection) -> [Piece]? {
        guard let document = selection.document, !document.isLocked, document.allowsCopying else { return nil }
        var result = [Piece]()
        let groups = Dictionary(grouping: selection.parts, by: { $0.page })
        for (page, parts) in groups {
            guard page.document === document, let reading = try? page.readingPage(),
                  let runs = reading.taggedRuns else { return nil }
            let source = reading.text as NSString
            // Parts are normalized in page order. Avoid rescanning the whole
            // selection for each disjoint range in a long document.
            let ranges = parts.compactMap { Range($0.range) }
            for run in runs {
                var low = 0, high = ranges.count
                while low < high {
                    let middle = (low + high) / 2
                    if ranges[middle].upperBound <= run.range.lowerBound { low = middle + 1 }
                    else { high = middle }
                }
                for range in ranges[low...] {
                    if range.lowerBound >= run.range.upperBound { break }
                    let clipped = range.clamped(to: run.range)
                    if !clipped.isEmpty {
                        result.append(Piece(page: page.index, run: run, range: clipped, source: source))
                    }
                }
            }
        }
        guard !result.isEmpty else { return nil }
        return result.sorted { ($0.run.rank, $0.page, $0.range.lowerBound) < ($1.run.rank, $1.page, $1.range.lowerBound) }
    }

    public static func paragraph(for selection: PDFSelection, page: Int, offset: Int) -> [(page: Int, range: Range<Int>)]? {
        guard let ordered = pieces(selection),
              let hit = ordered.first(where: { $0.page == page && $0.range.contains(offset) }) else { return nil }
        return ordered.filter { $0.run.paragraph == hit.run.paragraph }.map { ($0.page, $0.range) }
    }

    public static func content(for selection: PDFSelection, startingAt start: (page: Int, offset: Int)? = nil,
                               joining join: (String, inout String) -> Void) -> Content? {
        guard let ordered = pieces(selection) else { return nil }
        return assemble(ordered, firstOffset: { page, range in
            guard let start else { return range.lowerBound }
            return page == start.page ? start.offset : nil
        }, joining: join)
    }

    public static func visiblePassages(for selection: PDFSelection, firstOffset: (Range<Int>) -> Int?,
                                       joining join: (String, inout String) -> Void) -> [Passage]? {
        guard let ordered = pieces(selection) else { return nil }
        return assemble(ordered, firstOffset: { firstOffset($1) }, joining: join)?.passages ?? []
    }

    private static func assemble(_ ordered: [Piece], firstOffset: (Int, Range<Int>) -> Int?,
                                 joining join: (String, inout String) -> Void) -> Content? {
        var passages = [Passage]()
        var first: (Int, Int)?
        var previous: Piece?
        var previousEndsInSpace = false
        for piece in ordered {
            var range = piece.range
            if first == nil {
                guard let start = firstOffset(piece.page, range), range.contains(start) else { continue }
                range = start..<range.upperBound
            }
            let raw = piece.source.substring(with: NSRange(range))
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if first == nil { first = (piece.page, range.lowerBound) }
            if let previous, previous.run.paragraph == piece.run.paragraph {
                let last = passages.count - 1
                if previous.page == piece.page, previous.range.upperBound == range.lowerBound,
                   raw.first?.isWhitespace == false, !previousEndsInSpace {
                    passages[last].text += text
                } else {
                    join(text, &passages[last].text)
                }
                passages[last].ranges.append((piece.page, range))
            } else {
                passages.append(Passage(text: text, ranges: [(piece.page, range)]))
            }
            previous = piece
            previousEndsInSpace = raw.last?.isWhitespace == true
        }
        guard let first else { return nil }
        return Content(passages: passages, first: first)
    }
}
