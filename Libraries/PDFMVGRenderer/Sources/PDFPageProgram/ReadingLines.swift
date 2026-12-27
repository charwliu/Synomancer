import CoreGraphics
import Foundation

public struct PDFReadingLine: Sendable {
    public let text: String
    /// Unrotated PDF user coordinates, suitable for source anchors and crops.
    public let bounds: CGRect
}

extension PDFReadingDocument {
    /// Return fragments in content order. Keep widely separated columns
    /// independent so the consumer can impose its own reading order.
    public func lines(_ number: Int) throws -> [PDFReadingLine] {
        let page = try text(number)
        let geometry = try geometry(number)
        let inverse = geometry.userToPage.inverted()
        let crop = CGRect(origin: .zero, size: geometry.size)
        let bytes = Array(page.text.utf8)
        var result = [PDFReadingLine]()
        var line = ""
        var bounds = CGRect.null
        var previous: PDFTextQuad?
        var offset = 0
        func finish() {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, !bounds.isEmpty {
                result.append(.init(text: value, bounds: bounds.applying(inverse)))
            }
            line = ""
            bounds = .null
            previous = nil
        }
        for (index, cluster) in page.clusters.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            let gap = bytes[offset..<cluster.utf8.lowerBound]
            offset = cluster.utf8.upperBound
            var box = CGRect.null
            for quad in cluster.quads {
                for p in quad.points { box = box.union(CGRect(origin: p, size: .zero)) }
            }
            box = box.intersection(crop)
            guard !box.isEmpty, let first = cluster.quads.first else { finish(); continue }
            if gap.contains(10) || gap.contains(13) {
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
            let text = String(decoding: bytes[cluster.utf8], as: UTF8.self)
            // ActualText may contain several logical lines with one shared box.
            for (i, part) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
                if i > 0 { finish() }
                line += part
                bounds = bounds.union(box)
            }
            previous = cluster.quads.last
        }
        finish()
        return result
    }
}
