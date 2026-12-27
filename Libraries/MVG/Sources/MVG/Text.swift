import GraphicsCore
import GraphicsCoreHB

extension VectorPath {
    /// Baseline-relative outlines. Record the TextBlob instead to preserve bitmap glyphs.
    public static func text(_ string: String, request: FontRequest, fonts: HBFonts? = nil) throws -> VectorPath {
        let source = TextIndexMap(string)
        let selected = try fonts ?? HBSystemFonts.shared.fonts(for: string, families: request.descriptor.families,
                                                              languages: request.language.map { [$0] } ?? [])
        let blob = try selected.shape(source.range(0..<string.utf8.count, in: .utf8), request: request)
        var result = VectorPath()
        for run in blob.runs {
            let recorded = RecordedRun(run, lease: blob.fonts, placement: .identity, stroke: nil)
            for (index, glyph) in run.glyphs.enumerated() {
                if let path = try blob.fonts.outline(glyph.id, in: run.font) {
                    let placed = try path.transformed(by: recorded.placement(at: index))
                    func point(_ p: Point2D) -> Point { .init(Float(p.x), Float(p.y)) }
                    for element in placed {
                        switch element {
                        case .move(let p): result.move(to: point(p))
                        case .line(let p): result.line(to: point(p))
                        case .quad(let a, let p): result.quad(to: point(p), control: point(a))
                        case .cubic(let a, let b, let p):
                            result.cubic(to: point(p), control1: point(a), control2: point(b))
                        case .close: result.close()
                        }
                    }
                }
            }
        }
        return result
    }
}
