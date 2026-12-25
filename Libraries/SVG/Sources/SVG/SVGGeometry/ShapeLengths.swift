import Foundation
import GraphicsCore
@_spi(Values) import CSS

/// Resolves and caches font measurements only for shapes that use relative lengths.
final class ShapeFontLengths {
    private struct Sample {
        var advance: Double? = nil
        var metrics: FontMetrics? = nil
    }

    private final class Measurements {
        let request: FontRequest
        let explicitLineHeight: Double?
        var samples: [String: Sample] = [:]

        init(_ request: FontRequest, lineHeight: Double?) {
            self.request = request
            explicitLineHeight = lineHeight
        }

        func sample(_ scalar: String, using shaper: (any SVGTextShaper)?) throws -> Sample {
            if let result = samples[scalar] { return result }
            var result = Sample()
            if let shaper {
                let text = TextIndexMap(scalar)
                do {
                    let blob = try shaper.shape(text.range(0..<1, in: .unicodeScalar), font: request)
                    if let run = blob.runs.first, let glyph = run.glyphs.first, glyph.id.value != 0 {
                        // Core Text and HarfBuzz represent vertical inline advances on different axes.
                        result.advance = hypot(glyph.advance.x, glyph.advance.y)
                        result.metrics = try blob.fonts.face(run.font).metrics
                    }
                } catch FontError.invalidResource {
                    // Use the CSS fallback when the requested glyph cannot be measured.
                }
            }
            samples[scalar] = result
            return result
        }

        func lineHeight(using shaper: (any SVGTextShaper)?) throws -> Double {
            if let height = explicitLineHeight { return height }
            let size = request.size
            guard let metrics = try sample("0", using: shaper).metrics else { return 1.2 * size }
            return max(0, metrics.ascent + metrics.descent + metrics.leading) * size
        }
    }

    private let root: Measurements
    private let current: Measurements
    private let shaper: (any SVGTextShaper)?
    private let sizeAdjust: Double?

    init(textFont: FontRequest, sizeAdjust: Double? = nil, shaper: (any SVGTextShaper)?) {
        let metrics = Measurements(textFont, lineHeight: nil)
        root = metrics
        current = metrics
        self.shaper = shaper
        self.sizeAdjust = sizeAdjust
    }

    init(styles: [CSSComputedStyle], viewport: Size2D, shaper: (any SVGTextShaper)?) throws {
        let initial = try FontRequest(descriptor: .init(families: ["serif"]), size: 16, style: .normal,
                                      language: nil, script: nil, features: FontFeatures([:]), orientation: .horizontal)
        let context = try CSSLengthContext(basis: 16, em: 16, rem: 16, ex: 8, ch: 8, viewport: viewport)
        var font = try CSSComputedStyle(values: [:]).svgFont(parent: initial, context: context, inheritedLineHeight: nil)
        var root: CSSFont?
        for style in styles {
            let size = font.request.size
            let context = try CSSLengthContext(basis: size, em: size, rem: root?.request.size ?? 16,
                ex: size / 2, ch: size / 2, viewport: viewport, cap: nil, ic: nil,
                lh: font.lineHeight, rlh: root?.lineHeight, verticalInlineAxis: style.verticalViewportInlineAxis)
            do { font = try style.svgFont(parent: font.request, context: context, inheritedLineHeight: font.lineHeight) }
            catch CSSError.unsupported { }
            catch CSSError.invalidEnvironment { }
            if root == nil { root = font }
        }
        let rootFont = root ?? font
        self.root = Measurements(rootFont.request, lineHeight: rootFont.lineHeight)
        current = Measurements(font.request, lineHeight: font.lineHeight)
        self.shaper = shaper
        sizeAdjust = styles.last?["font-size-adjust"].flatMap { Double($0.tokens) }
    }

    func context(for units: Set<String>, basis: Double, viewport: Size2D,
                 verticalInlineAxis: Bool = false) throws -> CSSLengthContext {
        let size = current.request.size
        let zero = units.isDisjoint(with: ["ex", "ch", "cap"]) ? Sample() : try current.sample("0", using: shaper)
        let scale = zero.metrics?.sizeAdjustScale(sizeAdjust) ?? 1
        let cap = zero.metrics.map { ($0.capHeight ?? $0.ascent) * size * scale }
        var ic: Double?
        if units.contains("ic") {
            let sample = try current.sample("水", using: shaper)
            ic = sample.advance.map { $0 * (sample.metrics?.sizeAdjustScale(sizeAdjust) ?? 1) }
        }
        let lh = units.contains("lh") ? try current.lineHeight(using: shaper) : nil
        let rlh = units.contains("rlh") ? try root.lineHeight(using: shaper) : nil
        let chFallback = current.request.orientation == .horizontal ? size / 2 : size
        return try CSSLengthContext(basis: basis, em: size, rem: root.request.size,
            ex: zero.metrics?.xHeight.map { $0 * size * scale } ?? size / 2,
            ch: zero.advance.map { $0 * scale } ?? chFallback,
            viewport: viewport, cap: cap, ic: ic, lh: lh, rlh: rlh, verticalInlineAxis: verticalInlineAxis)
    }
}
