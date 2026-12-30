import CoreGraphics
import Foundation
import GraphicsCore

/// Corners are in reading order in the top-left page coordinate system.
public struct PDFTextQuad: Sendable, Equatable {
    let leadingTop, trailingTop, trailingBottom, leadingBottom: Point2D
    public var topLeft: CGPoint { leadingTop.platform }
    public var topRight: CGPoint { trailingTop.platform }
    public var bottomRight: CGPoint { trailingBottom.platform }
    public var bottomLeft: CGPoint { leadingBottom.platform }

    init(topLeft: Point2D, topRight: Point2D, bottomRight: Point2D, bottomLeft: Point2D, visible: Bool) {
        leadingTop = topLeft
        trailingTop = topRight
        trailingBottom = bottomRight
        leadingBottom = bottomLeft
        self.visible = visible
    }

    init(topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint, visible: Bool) {
        self.init(topLeft: Point2D(topLeft), topRight: Point2D(topRight), bottomRight: Point2D(bottomRight),
                  bottomLeft: Point2D(bottomLeft), visible: visible)
    }
    public let visible: Bool

    var vertices: [Point2D] { [leadingTop, trailingTop, trailingBottom, leadingBottom] }
    public var points: [CGPoint] { vertices.map(\.platform) }

    func distance(to p: CGPoint) -> Double {
        var positive = false
        var negative = false
        var best = Double.infinity
        let v = points
        for i in 0..<4 {
            let a = v[i]
            let b = v[(i + 1) % 4]
            let x = b.x - a.x
            let y = b.y - a.y
            let u = p.x - a.x
            let w = p.y - a.y
            let cross = x * w - y * u
            positive = positive || cross > 0
            negative = negative || cross < 0
            let scale = min(1, max(0, (x * u + y * w) / max(1e-20, x * x + y * y)))
            best = min(best, hypot(u - scale * x, w - scale * y))
        }
        return positive != negative ? 0 : best
    }
}

struct ReadingGlyph {
    let text: String?
    let style: ReadingStyle
    let quad: PDFTextQuad
    let start, end: Point2D
    let matrix: Affine2D

    init(
        text: String?, face: ReadingFace, transform t: Affine2D, width: Double, ascent: Double, descent: Double, visible: Bool,
        vertical: VerticalMetrics.Entry? = nil, glyphQuad: PDFTextQuad? = nil
    ) throws {
        self.text = text
        style = ReadingStyle(face: face, size: min(4096, max(0.1, hypot(t.c, t.d))))
        let top = ascent > 0 ? -ascent : -0.8
        let bottom = descent > 0 ? descent : 0.2
        let right = width == 0 ? 0.25 : width
        let tl = Point2D(x: 0, y: top).applying(t)
        let tr = Point2D(x: right, y: top).applying(t)
        let br = Point2D(x: right, y: bottom).applying(t)
        let bl = Point2D(x: 0, y: bottom).applying(t)
        if let vertical {
            // The glyph itself stays upright. Reading order and selection edges follow the column.
            let direction: Double = vertical.advance > 0 ? -1 : 1
            matrix = Affine2D(a: 0, b: direction, c: -direction, d: 0,
                                       tx: vertical.x / 1000, ty: -vertical.y / 1000).concatenating(t)
            start = Point2D.zero.applying(matrix)
            end = Point2D(x: abs(vertical.advance) / 1000, y: 0).applying(matrix)
            quad = direction > 0
                ? PDFTextQuad(topLeft: tr, topRight: br, bottomRight: bl, bottomLeft: tl, visible: visible)
                : PDFTextQuad(topLeft: bl, topRight: tl, bottomRight: tr, bottomLeft: br, visible: visible)
        } else {
            matrix = t
            start = Point2D.zero.applying(t)
            end = Point2D(x: width, y: 0).applying(t)
            quad = glyphQuad ?? PDFTextQuad(topLeft: tl, topRight: tr, bottomRight: br, bottomLeft: bl, visible: visible)
        }
        guard quad.vertices.allSatisfy({ abs($0.x) <= 1e9 && abs($0.y) <= 1e9 }) else {
            throw PDFUnsupported("text coordinates")
        }
    }

    // Some producers simulate bold by painting the same label repeatedly.
    // Compare the full glyph transform, not just overlapping word rectangles.
    private func overprints(_ other: Self) -> Bool {
        guard quad.visible, other.quad.visible, style.face == other.style.face, let text, !text.isEmpty, text == other.text,
              matrix.a == other.matrix.a, matrix.b == other.matrix.b,
              matrix.c == other.matrix.c, matrix.d == other.matrix.d else { return false }
        let advance = hypot(end.x - start.x, end.y - start.y)
        let tolerance = min(advance * 0.45, hypot(matrix.a, matrix.b) * 0.1)
        return tolerance > 0 && hypot(start.x - other.start.x, start.y - other.start.y) <= tolerance
    }

    static func overprint(in records: [Self], at index: Int, since lower: Int,
                          replacements: [Int: PageSpan]) throws -> (length: Int, end: Int)? {
        guard index > lower else { return nil }
        let next = records[index], prior = records[index - 1]
        // A normal advance, including small negative kerning, can't repeat the run.
        let x = next.start.x - (prior.start.x + prior.end.x) / 2
        let y = next.start.y - (prior.start.y + prior.end.y) / 2
        guard next.quad.visible, let text = next.text, !text.isEmpty,
              x * prior.matrix.a + y * prior.matrix.b < 0 else { return nil }
        let limit = min(128, index - lower, records.count - index)
        for length in 1...limit {
            let first = index - length
            guard next.overprints(records[first]) else { continue }
            // Compare additional passes with the original to avoid merging
            // a sequence of slowly drifting labels. Keep ActualText intact.
            var cursor = index
            while cursor + length <= records.count {
                guard (0..<length).allSatisfy({
                    replacements[cursor + $0] == nil && records[cursor + $0].overprints(records[first + $0])
                }) else { break }
                try Task.checkCancellation()
                cursor += length
            }
            if cursor > index { return (length, cursor) }
        }
        return nil
    }

    func separator(after previous: Self) -> String {
        let t = previous.matrix
        let em = hypot(t.a, t.b)
        guard em > 0 else { return "" }
        let x = start.x - previous.end.x
        let y = start.y - previous.end.y
        let along = (x * t.a + y * t.b) / em
        let across = abs(x * t.b - y * t.a) / em
        if across > 0.55 * hypot(t.c, t.d) || along < -1.5 * em { return "\n" }
        return along > 0.18 * em ? " " : ""
    }
}

extension PageSpan {
    func replacement() throws -> String? {
        guard let data = actualText else { return nil }
        return try Self.decodePDFString(data)
    }

    static func decodePDFString(_ data: Data) throws -> String {
        if data.starts(with: [0xfe, 0xff]) {
            return try require(String(data: data.dropFirst(2), encoding: .utf16BigEndian), "ActualText UTF16")
        }
        if data.starts(with: [0xef, 0xbb, 0xbf]) {
            return try require(String(data: data.dropFirst(3), encoding: .utf8), "ActualText UTF8")
        }
        let accents = Array("˘ˇˆ˙˝˛˚˜".unicodeScalars)
        let symbols = Array("•†‡…—–ƒ⁄‹›−‰„“”‘’‚™ﬁﬂŁŒŠŸŽıłœšž".unicodeScalars)
        var text = ""
        for byte in data {
            switch byte {
            case 24...31: text.unicodeScalars.append(accents[Int(byte) - 24])
            case 128...158: text.unicodeScalars.append(symbols[Int(byte) - 128])
            case 160: text.append("€")
            case 127, 159, 173: throw PDFUnsupported("undefined PDFDocEncoding")
            default: text.unicodeScalars.append(Unicode.Scalar(byte))
            }
        }
        return text
    }
}

public struct PDFTextCluster: Sendable {
    // Page interpretation caps glyphs at 50,000 and decoded text at 4 MiB.
    // Store all three offsets without growing the per-cluster working set.
    private let bytes, units, records: Range<Int32>
    public let quads: [PDFTextQuad]

    public var utf8: Range<Int> { Int(bytes.lowerBound)..<Int(bytes.upperBound) }
    public var glyphs: Range<Int> { Int(records.lowerBound)..<Int(records.upperBound) }
    /// Offsets in PDFPage.string, including gaps inferred between glyphs.
    @_spi(PDFRendering) public var utf16: Range<Int> { Int(units.lowerBound)..<Int(units.upperBound) }

    fileprivate init(utf8: Range<Int>, utf16: Range<Int>, glyphs: Range<Int>, quads: [PDFTextQuad]) {
        bytes = Int32(utf8.lowerBound)..<Int32(utf8.upperBound)
        units = Int32(utf16.lowerBound)..<Int32(utf16.upperBound)
        records = Int32(glyphs.lowerBound)..<Int32(glyphs.upperBound)
        self.quads = quads
    }
}

/// Placement only, without retaining image streams or decoded pixels.
struct ReadingImageArea: Sendable {
    let bounds: Rect2D
    let inverse: Affine2D

    func contains(_ p: Point2D) -> Bool {
        guard p.x >= bounds.origin.x, p.x < bounds.origin.x + bounds.size.width,
              p.y >= bounds.origin.y, p.y < bounds.origin.y + bounds.size.height else { return false }
        let x = inverse.a * p.x + inverse.c * p.y + inverse.tx
        let y = inverse.b * p.x + inverse.d * p.y + inverse.ty
        return (0...1).contains(x) && (0...1).contains(y)
    }
}

public struct PDFReadingPage: Sendable {
    let imageAreas: [ReadingImageArea]
    public let number: Int
    public let pageSize: Size2D
    public var size: CGSize { pageSize.platform }
    public let text: String
    public let clusters: [PDFTextCluster]
    public let unmapped: Int
    let identity: UUID
    let displayWidth: Double?
    private let overprints: [Range<Int>]
    let styles: [ReadingStyleRun]
    /// Authored order, expressed in UTF-16 offsets into the unchanged page string.
    public let taggedRuns: [PDFTaggedRun]?
    /// Authored narration order, including described images with no text range.
    public let narrationRuns: [PDFTaggedRun]?

    /// A legacy view can expose several physical ranges for one reading position.
    @_spi(PDFRendering) public func isOverprinted(atUTF16 offset: Int) -> Bool {
        guard !overprints.isEmpty, offset >= 0, offset < text.utf16.count else { return false }
        let index = String.Index(utf16Offset: offset, in: text)
        guard let byte = index.samePosition(in: text.utf8) else { return false }
        let position = text.utf8.distance(from: text.utf8.startIndex, to: byte)
        return overprints.contains { $0.contains(position) }
    }

    init(number: Int, size: CGSize, identity: UUID, records: [ReadingGlyph], spans: [PageSpan], order: ReadingStructure.Order?,
         displayWidth: Double? = nil, imageAreas: [ReadingImageArea] = []) throws {
        self.imageAreas = imageAreas
        self.displayWidth = displayWidth
        self.number = number
        self.pageSize = Size2D(size)
        self.identity = identity
        var replacements = [Int: PageSpan]()
        for span in spans where span.actualText != nil && !span.glyphRange.isEmpty {
            // BDC scopes are recorded outermost first.
            if replacements[span.glyphRange.lowerBound] == nil { replacements[span.glyphRange.lowerBound] = span }
        }
        var result = ""
        var styles = [ReadingStyleRun]()
        var utf16 = 0
        var entries = [PDFTextCluster]()
        var i = 0
        var missing = 0
        var previous: ReadingGlyph?
        var overprints = [Range<Int>]()
        var runStart = 0
        while i < records.count {
            if i % 256 == 0 { try Task.checkCancellation() }
            let span = replacements[i]
            if let span {
                runStart = span.glyphRange.upperBound
            } else if let run = try ReadingGlyph.overprint(in: records, at: i, since: runStart,
                                                          replacements: replacements) {
                let first = entries[entries.count - run.length]
                overprints.append(first.utf8.lowerBound..<result.utf8.count)
                i = run.end
                runStart = i
                continue
            }
            let record = records[i]
            let range = span?.glyphRange ?? i..<(i + 1)
            let value = try span?.replacement() ?? record.text
            i = range.upperBound
            if value == nil { missing += 1 }
            let string = value ?? "\u{fffd}"
            guard !string.isEmpty else { continue }
            if let previous, result.last?.isWhitespace == false, string.first?.isWhitespace == false {
                let separator = record.separator(after: previous)
                result += separator
                utf16 += separator.utf16.count
            }
            previous = records[i - 1]
            let length = string.utf16.count
            if let last = styles.last, last.style == record.style, NSMaxRange(last.range) == utf16 {
                styles[styles.count - 1].range.length += length
            } else {
                styles.append(.init(style: record.style, range: NSRange(location: utf16, length: length)))
            }
            utf16 += length
            let lower = result.utf8.count
            result += string
            guard result.utf8.count <= 4 << 20 else { throw PDFUnsupported("page text limit") }
            entries.append(.init(utf8: lower..<result.utf8.count, utf16: (utf16 - length)..<utf16,
                                 glyphs: range, quads: records[range].map(\.quad)))
        }
        text = result
        // A base and combining mark can come from separate text shows.
        // Keep both in the same hit target, even across font changes.
        var merged = [PDFTextCluster]()
        for entry in entries {
            let boundary = result.utf8.index(result.startIndex, offsetBy: entry.utf8.lowerBound)
            if String.Index(boundary, within: result) == nil, let old = merged.popLast() {
                guard old.quads.count + entry.quads.count <= 1024 else {
                    throw PDFUnsupported("combining cluster limit")
                }
                merged.append(
                    .init(
                        utf8: old.utf8.lowerBound..<entry.utf8.upperBound,
                        utf16: old.utf16.lowerBound..<entry.utf16.upperBound,
                        glyphs: old.glyphs.lowerBound..<entry.glyphs.upperBound, quads: old.quads + entry.quads))
            } else {
                merged.append(entry)
            }
        }
        narrationRuns = try order?.runs(in: result, clusters: merged, spans: spans, size: pageSize)
        if order?.images.isEmpty == false {
            let textRuns = narrationRuns?.filter { $0.imageBounds == nil }
            taggedRuns = textRuns?.isEmpty == false ? textRuns : nil
        } else { taggedRuns = narrationRuns }
        self.styles = styles
        self.overprints = overprints
        clusters = merged
        unmapped = missing
    }

    public func position(at point: CGPoint, tolerance: Double = 8) -> PDFTextPosition? {
        var best = tolerance
        var match: PDFTextPosition?
        for cluster in clusters {
            for quad in cluster.quads {
                let d = quad.distance(to: point)
                if d <= best {
                    best = d
                    match = PDFTextPosition(identity: identity, page: number, offset: cluster.utf8.lowerBound, displayWidth: displayWidth)
                }
            }
        }
        return match
    }

    var utf16Count: Int { clusters.last?.utf16.upperBound ?? 0 }

    /// Both coordinate systems are ordered. An inferred separator can fall
    /// between clusters, while one cluster can span several UTF-16 units.
    func overlapping(_ range: Range<Int>, offsets: (PDFTextCluster) -> Range<Int>) -> ArraySlice<PDFTextCluster> {
        func first(_ matches: (Range<Int>) -> Bool) -> Int {
            var low = 0, high = clusters.count
            while low < high {
                let mid = low + (high - low) / 2
                if matches(offsets(clusters[mid])) { high = mid } else { low = mid + 1 }
            }
            return low
        }
        guard !range.isEmpty else { return [] }
        let start = first { $0.upperBound > range.lowerBound }
        let end = first { $0.lowerBound >= range.upperBound }
        return clusters[start..<end]
    }

    func fragment(_ range: Range<Int>) -> PDFTextFragment? {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= text.utf8.count else { return nil }
        let bytes = text.utf8
        let selected = overlapping(range) { $0.utf8 }
        guard let first = selected.first, let last = selected.last else { return nil }
        let r = first.utf8.lowerBound..<last.utf8.upperBound
        return PDFTextFragment(
            page: number, utf8: r,
            text: String(decoding: bytes.dropFirst(r.lowerBound).prefix(r.count), as: UTF8.self),
            quads: selected.flatMap(\.quads))
    }
}

public struct PDFTextPosition: Sendable, Equatable {
    let identity: UUID
    public let page, offset: Int
    var displayWidth: Double?
}

public struct PDFTextFragment: Sendable {
    public let page: Int
    public let utf8: Range<Int>
    public let text: String
    public let quads: [PDFTextQuad]
}

// Only screen presentation and new highlights use bands. Keep individual glyphs
// for text extraction, hit testing, redaction and baseline decorations.
extension PDFTextFragment {
    @_spi(PDFRendering) public var highlightBands: [PDFTextQuad] {
        PDFTextQuad.bands(quads)
    }
}

extension PDFTextQuad {
    static func bands(_ quads: [PDFTextQuad]) -> [PDFTextQuad] {
        var result = [PDFTextQuad]()
        var band = CGRect.null
        var anchor = CGRect.null
        func flush() {
            guard !band.isNull else { return }
            result.append(.init(topLeft: band.origin, topRight: CGPoint(x: band.maxX, y: band.minY),
                                bottomRight: CGPoint(x: band.maxX, y: band.maxY),
                                bottomLeft: CGPoint(x: band.minX, y: band.maxY), visible: true))
            band = .null
            anchor = .null
        }
        for quad in quads {
            let a = quad.topLeft, b = quad.topRight, c = quad.bottomRight, d = quad.bottomLeft
            guard quad.visible, b.x > a.x, d.y > a.y,
                  abs(a.y - b.y) < 0.01, abs(d.y - c.y) < 0.01,
                  abs(a.x - d.x) < 0.01, abs(b.x - c.x) < 0.01 else {
                flush()
                result.append(quad)
                continue
            }
            let box = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: d.y - a.y)
            if !band.isNull {
                // Compare against the tallest run, not the expanding union.
                // This keeps subscripts from joining two successive lines.
                let gap = max(box.minX - band.maxX, band.minX - box.maxX)
                let overlap = min(anchor.maxY, box.maxY) - max(anchor.minY, box.minY)
                let height = max(anchor.height, box.height)
                if gap > height * 0.65 || overlap < min(anchor.height, box.height) * 0.45 ||
                    abs(anchor.midY - box.midY) > height * 0.48 {
                    flush()
                }
            }
            if anchor.isNull || box.height > anchor.height { anchor = box }
            band = band.union(box)
        }
        flush()
        return result
    }
}

// Both explicit forms and synthesized highlights have already been transformed
// into page coordinates. Only replace a matching run of simple filled rectangles.
// Keep the original paint, clipping, blend groups and annotation footprint.
extension Interpreter {
    func joinHighlightRects(from start: Int, coordinateCount: Int) {
        guard (16...131072).contains(coordinateCount), coordinateCount.isMultiple(of: 8) else { return }
        let count = coordinateCount / 8
        var quads = [PDFTextQuad]()
        var first: Int?
        var last: Int?
        var winding: Bool?
        for index in start..<commands.count {
            switch commands[index] {
            case .save, .restore, .clip, .beginTransparency, .endTransparency: continue
            case .path(let path, let paint):
                guard paint.stroke == nil, paint.rule == .nonZero, path.count.isMultiple(of: 5),
                      path.count / 5 <= count - quads.count else { return }
                if let first, let last, case .path(_, let original) = commands[first] {
                    guard index == last + 1 else { return }
                    switch (original.fill, paint.fill) {
                    case (.solid(let a), .solid(let b)) where a == b: break
                    case (.color(let a), .color(let b)) where a == b: break
                    default: return
                    }
                } else {
                    switch paint.fill {
                    case .solid, .color: first = index
                    default: return
                    }
                }
                last = index
                for i in stride(from: 0, to: path.count, by: 5) {
                    guard case .move(let a) = path[i], case .line(let b) = path[i+1],
                          case .line(let c) = path[i+2], case .line(let d) = path[i+3],
                          case .close = path[i+4], abs(a.y - b.y) < 0.01, abs(c.y - d.y) < 0.01,
                          abs(a.x - d.x) < 0.01, abs(b.x - c.x) < 0.01,
                          abs(c.x - a.x) > 0.01, abs(c.y - a.y) > 0.01 else { return }
                    let clockwise = (b.x > a.x) == (c.y > b.y)
                    if let winding, winding != clockwise { return }
                    winding = clockwise
                    let x = min(a.x, c.x), y = min(a.y, c.y)
                    let right = max(a.x, c.x), bottom = max(a.y, c.y)
                    quads.append(.init(topLeft: CGPoint(x: x, y: y), topRight: CGPoint(x: right, y: y),
                                       bottomRight: CGPoint(x: right, y: bottom), bottomLeft: CGPoint(x: x, y: bottom),
                                       visible: true))
                }
            default: return
            }
        }
        guard quads.count == count, let first, let last, case .path(_, let paint) = commands[first] else { return }
        let bands = PDFTextQuad.bands(quads)
        guard bands.count < count else { return }
        var path = [PathElement2D]()
        for band in bands {
            for (i, point) in band.points.enumerated() {
                let p = Point2D(x: point.x, y: point.y)
                path.append(i == 0 ? .move(p) : .line(p))
            }
            path.append(.close)
        }
        commands.replaceSubrange(first...last, with: [.path(path, paint)])
    }
}
