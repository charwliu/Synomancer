import CoreGraphics
import Foundation

/// Ink paths for stretched SVG text, in PDF page coordinates. The paths are
/// read from the painted content itself, so they survive closing the book.
public struct EBookPDFTextContours {
    private let glyphs: [CGPath]

    public init?(glyphs: [CGPath]) {
        guard !glyphs.isEmpty else { return nil }
        self.glyphs = glyphs
    }

    /// Resolve each visual line independently. A union of line bounds can
    /// include unrelated glyphs between columns or inside a bend.
    public static func highlight(lines: [CGRect], contours: Self?) -> (ink: CGPath?, boxes: [CGRect]) {
        let ink = CGMutablePath()
        var boxes: [CGRect] = []
        for line in lines {
            if let path = contours?.highlight(in: line) { ink.addPath(path) }
            else { boxes.append(line) }
        }
        return (ink.isEmpty ? nil : ink, boxes)
    }

    /// PDFKit returns the height of the whole line even for a single letter.
    /// Use the ink center to avoid picking up neighboring overhangs.
    public func highlight(in selection: CGRect) -> CGPath? {
        guard !selection.isEmpty, !selection.isInfinite else { return nil }
        let result = CGMutablePath()
        var margin = min(selection.width, selection.height)
        for glyph in glyphs {
            let box = glyph.boundingBoxOfPath
            guard selection.contains(CGPoint(x: box.midX, y: box.midY)) else { continue }
            result.addPath(glyph)
            // On a steep bend, the reported advance can be narrower than
            // the rotated ink. Allow overhang by one glyph, not a whole line.
            margin = max(margin, box.width, box.height)
        }
        guard !result.isEmpty else { return nil }
        // Reject mixed selections and unrelated page artwork. PDFKit should
        // keep the native highlight when only part of the hit has contours.
        let bounds = result.boundingBoxOfPath
        guard selection.insetBy(dx: -margin, dy: -margin).contains(bounds),
              bounds.insetBy(dx: -margin / 2, dy: -margin / 2).contains(
                CGPoint(x: selection.midX, y: selection.midY)) else { return nil }
        return result
    }
}
