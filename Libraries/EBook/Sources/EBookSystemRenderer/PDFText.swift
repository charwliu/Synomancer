import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
@_spi(PDFText) import GraphicsCoreHB
@_spi(PDFText) import GraphicsCoreHBCG
import EBookLayout

#if os(macOS)
extension EBookLayout.DictionaryPresentation {
    @_spi(Reader) public var lookupFont: (CGFont, CGFloat)? {
        guard let run = resolvedFont, let face = run.fonts.graphicsFont(run.id) else { return nil }
        return (face, run.size)
    }
}
#endif

enum PDFText {
    #if os(iOS)
    // Installed CJK faces may share a glyph between a Kangxi radical and
    // its ordinary ideograph. Quartz reverses that mapping to the radical.
    // Use the bundled face with a disambiguated cmap only for invisible ink.
    private static let radicals: [Unicode.Scalar: Unicode.Scalar] = {
        var result = [Unicode.Scalar: Unicode.Scalar]()
        for code in 0x2f00...0x2fd5 {
            guard let radical = Unicode.Scalar(code),
                  let unified = String(radical).precomposedStringWithCompatibilityMapping.unicodeScalars.first
            else { continue }
            result[unified] = radical
        }
        return result
    }()

    private static let searchableFace: (HBFonts, FontID)? = {
        let name = "SourceHanSansSC-Regular"
        guard let fonts = try? HBSystemFonts.shared.fonts(for: "", families: [name]),
              let id = fonts.pdfFace(postScriptName: name) else { return nil }
        return (fonts, id)
    }()

    private static func searchGlyph(_ range: GraphicsCore.TextRange, fonts: HBFonts, id: FontID,
                                    glyph: GlyphID) -> (CGFont, CGGlyph, Double)? {
        guard let span = try? range.source.convert(range, to: .utf8).bounds, span.count == 3 else { return nil }
        let bytes = range.source.text.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: span.lowerBound)
        guard let scalar = String(decoding: bytes[start...].prefix(3), as: UTF8.self).unicodeScalars.first,
              let radical = radicals[scalar],
              (try? fonts.embeddedGlyph(id, scalar: radical, index: 0)) == glyph,
              fonts.fontFile(id) == nil,
              let (alternate, face) = searchableFace,
              let replacement = try? alternate.embeddedGlyph(face, scalar: scalar, index: 0),
              let code = CGGlyph(exactly: replacement.value), code != 0,
              let width = try? alternate.nominalPDFAdvance(face, scalar: scalar), width > 0,
              let font = alternate.graphicsFont(face) else { return nil }
        return (font, code, width)
    }
    #endif

    static func withRecording(in context: CGContext, _ body: () -> Void) {
        guard context.width == 0 else { return body() }
        LayoutTextRecording.$emit.withValue({ blob, index, range, origin, matrix, target in
            guard let target = (target as? SystemCanvas)?.raw else { return }
            guard let baseline = try? GraphicsCG.point(origin), let transform = try? GraphicsCG.transform(matrix) else { return }
            recordText(blob, run: index, glyphRange: range, at: baseline,
                       transform: transform, in: target)
        }) {
            LayoutTextRecording.$span.withValue({ target, begin in
                guard let target = (target as? SystemCanvas)?.raw else { return }
                if begin { CGPDFContextBeginTag(target, .span, [:] as CFDictionary) }
                else { CGPDFContextEndTag(target) }
            }, operation: body)
        }
    }

    /// Keep HB outlines as the visible artwork. Quartz records the already shaped
    /// glyphs as searchable text without applying another shaping or layout pass.
    static func recordText(_ blob: TextBlob, run index: Int, glyphRange: Range<Int>,
                           at baseline: CGPoint, transform: CGAffineTransform = .identity, in context: CGContext) {
        // Do not materialize PDF fonts for bitmap tiles.
        guard context.width == 0, !glyphRange.isEmpty else { return }
        let run = blob.runs[index]
        guard let fonts = blob.fonts as? HBFonts, let font = fonts.graphicsFont(run.font) else { return }
        var ids: [CGGlyph] = []
        var positions: [CGPoint] = []
        var scales = [Int: CGFloat]()
        var alternateFonts = [Int: CGFont]()
        var needsRTLMark = false
        var cursor = glyphRange.lowerBound
        func appendOriginal(until end: Int) -> Bool {
            for glyph in run.glyphs[cursor..<end] {
                guard let id = CGGlyph(exactly: glyph.id.value) else { return false }
                ids.append(id)
                positions.append(CGPoint(x: glyph.position.x, y: -glyph.position.y))
            }
            cursor = end
            return true
        }
        if run.orientation == .horizontal, let mapping = blob.mapping {
            var origins: [Int: Point2D] = [:]
            for cluster in mapping.clusters where cluster.runIndex == index {
                let range = cluster.glyphRange
                guard range.lowerBound >= cursor, range.upperBound <= glyphRange.upperBound else { continue }
                #if os(iOS)
                if range.count == 1 {
                    let glyph = run.glyphs[range.lowerBound]
                    if glyph.advance.x > 0, let (alternate, code, width) = searchGlyph(
                        cluster.source, fonts: fonts, id: run.font, glyph: glyph.id) {
                        guard appendOriginal(until: range.lowerBound) else { return }
                        alternateFonts[ids.count] = alternate
                        scales[ids.count] = glyph.advance.x / (width * run.fontSize)
                        ids.append(code)
                        positions.append(CGPoint(x: glyph.position.x, y: -glyph.position.y))
                        cursor = range.upperBound
                        continue
                    }
                }
                #endif
                guard let letters = fonts.arabicPDFGlyphs(for: cluster.source, in: run.font) else { continue }
                let shaped = run.glyphs[range]
                guard let base = shaped.first(where: { $0.advance.x > 0 }) else { continue }
                // Marks can be first in visual order and carry GPOS offsets.
                // The trailing RTL caret is the unshifted left edge of the cell.
                if origins.isEmpty {
                    for stop in mapping.carets where stop.affinity == .upstream {
                        origins[stop.point.bounds.lowerBound] = stop.position
                    }
                }
                let origin = origins[cluster.source.bounds.upperBound] ?? base.position
                let width = shaped.reduce(0) { $0 + $1.advance.x }
                let nominal = letters.reduce(0) { $0 + $1.advanceInEm } * run.fontSize
                let scale = width / nominal
                guard scale.isFinite, scale > 0 else { continue }
                guard appendOriginal(until: range.lowerBound) else { return }
                // A mark at the visual start of an RTL span can attach to
                // preceding LTR text. Inside the span the preceding visual
                // cluster follows this one in source order, even across runs.
                if ids.isEmpty, range.lowerBound == 0, letters.last?.advanceInEm == 0,
                   let previous = mapping.clusters.last(where: { $0.runIndex < index }),
                   previous.source.bounds.upperBound <= cluster.source.bounds.lowerBound {
                    needsRTLMark = true
                }
                // PDF content is recorded left to right. Emit the source
                // scalars in visual order within the shaped cluster width.
                var x = origin.x
                for letter in letters.reversed() {
                    scales[ids.count] = scale
                    ids.append(letter.id)
                    positions.append(CGPoint(x: x, y: -origin.y))
                    x += letter.advanceInEm * run.fontSize * scale
                }
                cursor = range.upperBound
            }
        }
        guard appendOriginal(until: glyphRange.upperBound) else { return }
        let matrix = context.textMatrix
        let position = context.textPosition
        context.saveGState()
        context.concatenate(transform)
        context.translateBy(x: baseline.x, y: baseline.y)
        context.scaleBy(x: 1, y: -1)
        context.textMatrix = .identity
        context.setFont(font)
        context.setFontSize(run.fontSize)
        context.setTextDrawingMode(.invisible)
        if needsRTLMark, let mark = HBFonts.pdfRightToLeftMark, let start = positions.first {
            context.setFont(mark.font)
            context.showGlyphs([mark.glyph], at: [start])
            context.setFont(font)
        }
        if scales.isEmpty {
            context.showGlyphs(ids, at: positions)
        } else {
            for i in ids.indices {
                if !alternateFonts.isEmpty { context.setFont(alternateFonts[i] ?? font) }
                context.textMatrix = CGAffineTransform(a: scales[i] ?? 1, b: 0, c: 0, d: 1,
                                                       tx: positions[i].x, ty: positions[i].y)
                context.showGlyphs([ids[i]], at: [.zero])
            }
        }
        context.restoreGState()
        context.textMatrix = matrix
        context.textPosition = position
    }
}
