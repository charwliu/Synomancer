import CoreGraphics
import Foundation

public struct PDFReadingLine: Sendable {
    public let text: String
    /// Exact UTF-16 range in PDFReadingPage.text, including repeated words.
    public let range: Range<Int>
    /// Unrotated PDF user coordinates, suitable for source anchors and crops.
    public let bounds: CGRect
}

extension PDFReadingDocument {
    public func words(_ number: Int) throws -> [PDFReadingLine] {
        try text(number).fragments(geometry: geometry(number), words: true)
    }

    /// Return fragments in content order. Keep widely separated columns
    /// independent so the consumer can impose its own reading order.
    public func lines(_ number: Int) throws -> [PDFReadingLine] {
        try text(number).fragments(geometry: geometry(number), words: false)
    }
}

extension PDFReadingPage {
    public static func nativeWords(on source: PDFPageRef) throws -> [PDFReadingLine] {
        try nativeText(on: source).fragments(geometry: PageGeometry(source), words: true)
    }

    public static func nativeText(on source: PDFPageRef) throws -> PDFReadingPage {
        try PDFReadingSnapshot(reference: source.document).text(source.pageNumber)
    }

    /// For synchronous OCR clients that already hold a page. Reuse the
    /// document's unlocked state without persisting a password or text cache.
    public static func nativeWords(on source: CGPDFPage) throws -> [PDFReadingLine] {
        try nativeText(on: source).fragments(geometry: PageGeometry(source), words: true)
    }

    public static func nativeText(on source: CGPDFPage) throws -> PDFReadingPage {
        try Task.checkCancellation()
        guard let document = source.document, document.isUnlocked, document.allowsCopying else {
            throw PDFUnsupported("copy denied")
        }
        let geometry = try PageGeometry(source)
        let engine = try PageProgram.interpret(source, geometry, PageFontCache(), nil, reading: true)
        return try PDFReadingPage(number: source.pageNumber, size: geometry.size, identity: UUID(),
                                  records: engine.records, spans: engine.spans,
                                  order: ReadingStructure(document).order(source, engine))
    }

    public func lines(geometry: PageGeometry) throws -> [PDFReadingLine] {
        try fragments(geometry: geometry, words: false)
    }

    fileprivate func fragments(geometry: PageGeometry, words: Bool) throws -> [PDFReadingLine] {
        let inverse = geometry.userToPage.inverted()
        let crop = CGRect(origin: .zero, size: geometry.size)
        let bytes = Array(text.utf8)
        var result = [PDFReadingLine]()
        var line = ""
        var bounds = CGRect.null
        var previous: PDFTextQuad?
        var offset = 0
        var start = 0
        func finish() {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, !bounds.isEmpty {
                let leading = line.prefix { $0.isWhitespace }.utf16.count
                let lower = start + leading
                result.append(.init(text: value, range: lower..<(lower + value.utf16.count), bounds: bounds.applying(inverse)))
            }
            line = ""
            bounds = .null
            previous = nil
        }
        for (index, cluster) in clusters.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let gap = bytes[offset..<cluster.utf8.lowerBound]
            offset = cluster.utf8.upperBound
            let text = String(decoding: bytes[cluster.utf8], as: UTF8.self)
            let clusterStart = cluster.utf16.lowerBound
            var box = CGRect.null
            for quad in cluster.quads {
                for p in quad.points { box = box.union(CGRect(origin: p, size: .zero)) }
            }
            box = box.intersection(crop)
            guard !box.isEmpty, let first = cluster.quads.first else { finish(); continue }
            if (words && !gap.isEmpty) || gap.contains(10) || gap.contains(13) {
                finish()
            } else if let previous {
                let height = hypot(previous.bottomLeft.x - previous.topLeft.x,
                                   previous.bottomLeft.y - previous.topLeft.y)
                let distance = hypot(first.topLeft.x - previous.topRight.x,
                                     first.topLeft.y - previous.topRight.y)
                if distance > max(8, 1.5 * height) {
                    finish()
                } else if !gap.isEmpty {
                    line += String(decoding: gap, as: UTF8.self)
                }
            }
            // One ActualText replacement can span multiple words or lines.
            let parts = text.split(omittingEmptySubsequences: false) { words ? $0.isWhitespace : $0.isNewline }
            if parts.count > 8192 { throw PDFUnsupported("text fragment limit") }
            for (i, part) in parts.enumerated() {
                if i > 0 { finish() }
                guard !part.isEmpty else { continue }
                if line.isEmpty { start = clusterStart + part.startIndex.utf16Offset(in: text) }
                line += part
                bounds = bounds.union(box)
                previous = cluster.quads.last
            }
        }
        finish()
        return result
    }
}
