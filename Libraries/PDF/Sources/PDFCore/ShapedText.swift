import CoreGraphics
import Foundation
@_spi(Rendering) import GraphicsCore
@_spi(PDFText) import GraphicsCoreHB

/// Horizontal editing and preview share the same font selection, wrapping and
/// cluster geometry. Origins are measured from the top left. Line-local ink
/// and the output text matrix use the PDF baseline and positive Y upwards.
@_spi(PDFRendering) public struct PDFShapedText {
    public enum Alignment { case left, center, right, justified }
    public let lines: [Line]

    public init(_ text: String, font: String? = nil, size: Double, width: Double = 1e7,
                alignment: Alignment = .left) throws {
        let families = [font, "Helvetica", "PingFang SC", "SF Arabic"].compactMap { $0 }
        let fonts = try HBSystemFonts.pdfAuthoringFonts(for: text, families: families, preferred: font)
        let input = try TextIndexMap(text).range(0..<text.utf8.count, in: .utf8)
        let request = try FontRequest(descriptor: FontDescriptor(families: families), size: size,
            style: .normal, language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
        let flush: HBAlignment = switch alignment {
        case .left: .start
        case .center: .center
        case .right: .end
        case .justified: .justified
        }
        let string = text as NSString
        lines = try fonts.layout(input, request: request, extent: width, alignment: flush).map {
            Line(line: $0, fonts: fonts, string: string)
        }
    }

    public struct Line {
        fileprivate let line: HBLine
        fileprivate let fonts: HBFonts
        fileprivate let string: NSString
        public var origin: Point2D { line.origin }
        public var advance: Double { line.advance }
        public var ascent: Double { line.ascent }
        public var descent: Double { line.descent }

        private func outline(_ glyph: PositionedGlyph, run: GlyphRun, into target: Affine2D) throws -> [PathElement2D] {
            guard glyph.id.value != 0, let path = try fonts.outline(glyph.id, in: run.font) else {
                throw PDFUnsupported("missing outline for edited text")
            }
            let scale = Affine2D(a: run.fontSize, b: 0, c: 0, d: run.fontSize, tx: 0, ty: 0)
            let local = try glyph.transform.map { try Geometry64.compose($0, scale) } ?? scale
            let position = Affine2D(a: 1, b: 0, c: 0, d: 1, tx: glyph.position.x, ty: glyph.position.y)
            let t = try Geometry64.compose(Geometry64.compose(target, run.runToUser), Geometry64.compose(position, local))
            return try Geometry64.apply(t, to: path)
        }

        public func path() throws -> CGPath { try PDFGeometry.path(elements()) }

        public func elements() throws -> [PathElement2D] {
            var result = [PathElement2D]()
            let flip = Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 0)
            for run in line.blob.runs {
                for glyph in run.glyphs {
                    try Task.checkCancellation()
                    result += try outline(glyph, run: run, into: flip)
                }
            }
            return result
        }

        public func write(to page: PDFOutputPage, at matrix: CGAffineTransform) throws {
            try write(to: page, at: Affine2D(matrix))
        }

        public func write(to page: PDFOutputPage, at matrix: Affine2D) throws {
            // A ligature or a base plus marks must have exactly one ToUnicode entry.
            for cluster in line.mapping.clusters {
                try Task.checkCancellation()
                let run = line.blob.runs[cluster.runIndex]
                let glyphs = run.glyphs[cluster.glyphRange]
                guard let first = glyphs.first else { continue }
                let range = try cluster.source.source.convert(cluster.source, to: .utf16).bounds
                let source = string.substring(with: NSRange(location: range.lowerBound, length: range.count))
                let base = try Geometry64.apply(run.runToUser, to: first.position)
                let factor = 1000 / run.fontSize
                let normalize = Affine2D(a: factor, b: 0, c: 0, d: -factor, tx: -base.x * factor, ty: base.y * factor)
                let offset = Affine2D(translationX: base.x, y: -base.y)
                let width = glyphs.reduce(0.0) { $0 + $1.advance.x }
                let name = try fonts.pdfName(run.font)
                try page.writeGlyph(try require(UInt16(exactly: first.id.value)), text: source, font: name,
                               size: run.fontSize, matrix: offset.concatenating(matrix), advance: width * factor) {
                    var result = [PathElement2D]()
                    for glyph in glyphs {
                        result += try outline(glyph, run: run, into: normalize)
                    }
                    return result
                }
            }
        }
    }
}
