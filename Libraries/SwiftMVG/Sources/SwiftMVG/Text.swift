import CoreText
import Foundation

extension VectorPath {
    /// Shape one line with Core Text. The returned outlines are in top-down
    /// coordinates, anchored at the baseline. Bitmap-only glyphs have no path.
    public static func text(_ string: String, font: CTFont) -> VectorPath {
        let key = NSAttributedString.Key(kCTFontAttributeName as String)
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: string, attributes: [key: font]))
        var result = VectorPath()
        for run in CTLineGetGlyphRuns(line) as! [CTRun] {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let face = attributes[kCTFontAttributeName] as! CTFont
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            let range = CFRange(location: 0, length: count)
            CTRunGetGlyphs(run, range, &glyphs)
            CTRunGetPositions(run, range, &positions)
            for (glyph, p) in zip(glyphs, positions) {
                var t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: p.x, ty: -p.y)
                if let outline = CTFontCreatePathForGlyph(face, glyph, &t) {
                    result.append(VectorPath(outline))
                }
            }
        }
        return result
    }
}
