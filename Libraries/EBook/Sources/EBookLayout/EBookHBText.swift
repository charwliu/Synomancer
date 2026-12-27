import CoreGraphics
import Foundation
import GraphicsCore
import GraphicsCoreCG
@_spi(SVGLayout) @_spi(PDFText) import GraphicsCoreHB
@_spi(PDFText) import GraphicsCoreHBCG
import PublicationCore

extension NSAttributedString.Key {
    static let ebookHBFont = Self("EBookHBFont")
    static let ebookHBParagraph = Self("EBookHBParagraph")
}

final class EBookHBParagraph: NSObject {
    let style: HBParagraphStyle
    init(_ style: HBParagraphStyle) { self.style = style }
}

final class EBookHBFont: NSObject {
    let families: [String]
    let size: CGFloat
    let bold, italic: Bool
    let features: [String: Int]
    let metrics: FontMetrics?

    init(families: [String], size: CGFloat, bold: Bool = false, italic: Bool = false,
         features: [String: Int] = [:], metrics: FontMetrics? = nil) {
        self.families = families
        self.size = size
        self.bold = bold
        self.italic = italic
        self.features = features
        self.metrics = metrics
    }

    func resized(_ size: CGFloat) -> EBookHBFont {
        EBookHBFont(families: families, size: size, bold: bold, italic: italic, features: features, metrics: metrics)
    }
}

/// Resolve publication and platform fonts once per chapter. The attributed string
/// remains in the layout's UTF-16 domain, including object replacement characters.
struct EBookHBText {
    let source: TextIndexMap
    let fonts: HBFonts
    let spans: [HBSpan]
    let base: HBTextStyle

    init(_ text: NSAttributedString, embedded: [HBFonts], mode: EBookWritingMode, resources: HBFonts? = nil) throws {
        let source = TextIndexMap(text.string)
        let orientation: WritingOrientation = switch mode {
        case .horizontal: .horizontal
        case .verticalRightToLeft: .verticalRightToLeft
        case .verticalLeftToRight: .verticalLeftToRight
        }
        let fallback = EBookHBFont(families: ["Helvetica"], size: 18)
        var families: [String] = []
        var languages: [String] = []
        var seen = Set<String>()
        let string = text.string as NSString
        var spans: [HBSpan] = []
        var offset = 0
        while offset < text.length {
            try Task.checkCancellation()
            var effective = NSRange()
            let attrs = text.attributes(at: offset, effectiveRange: &effective)
            let font = attrs[.ebookHBFont] as? EBookHBFont ?? fallback
            for family in font.families where seen.insert(family).inserted { families.append(family) }
            // Attribute boundaries can fall inside a composed character. Keep
            // the font and source ownership of its first scalar for the cluster.
            let end = NSMaxRange(string.rangeOfComposedCharacterSequence(at: NSMaxRange(effective) - 1))
            let range = try source.range(offset..<end, in: .utf16)
            var style = try Self.style(font, attributes: attrs, orientation: orientation)
            if let language = style.font.language, !languages.contains(language) { languages.append(language) }
            if end == offset + 1, string.character(at: offset) == 0xfffc, let metrics = attrs[.ebookAttachmentMetrics] as? AttachmentMetrics {
                // Vertical CT delegates reserve ascent to the right. HB measures
                // ascent toward negative x and descent toward positive x.
                let vertical = mode != .horizontal
                style.attachment = try HBAttachment(id: String(offset), advance: metrics.advance,
                    ascent: vertical ? metrics.descent : metrics.ascent,
                    descent: vertical ? metrics.ascent : metrics.descent)
            }
            spans.append(HBSpan(range: range, style: style))
            offset = end
        }
        if !seen.contains("Helvetica") { families.append("Helvetica") }
        self.source = source
        self.spans = spans
        fonts = try resources ?? HBSystemFonts.shared.fonts(for: text.string, families: families, languages: languages, embedded: embedded)
        base = try Self.style(fallback, attributes: [:], orientation: orientation)
    }

    private static func style(_ font: EBookHBFont, attributes: [NSAttributedString.Key: Any],
                              orientation: WritingOrientation) throws -> HBTextStyle {
        let descriptor = try FontDescriptor(families: font.families, weight: font.bold ? 700 : 400)
        let kern = attributes[.ebookKern] as? NSNumber
        var features = font.features
        if kern?.doubleValue == 0 { features["kern"] = 0 }
        let language = attributes[.ebookLanguage] as? String
        var style = try HBTextStyle(font: FontRequest(descriptor: descriptor, size: font.size,
            style: font.italic ? .italic : .normal, language: language?.isEmpty == false ? language : nil,
            script: nil, features: FontFeatures(features), orientation: orientation))
        style.tracking = ((attributes[.ebookTracking] as? NSNumber) ?? kern)?.doubleValue ?? 0
        style.underline = (attributes[.ebookUnderline] as? NSNumber)?.boolValue == true
        if let color = attributes[.ebookForeground] as! CGColor? {
            style.foreground = try ColorValue(EBookPageArtwork.Builder.ink(color).components, in: .sRGB)
        }
        style.paragraph = (attributes[.ebookHBParagraph] as? EBookHBParagraph)?.style
        return style
    }

    private func input(_ range: Range<Int>, extent: CGFloat, mode: EBookWritingMode?, alignment: CGFloat? = nil)
        throws -> (GraphicsCore.TextRange, HBTextStyle, [HBSpan]) {
        let orientation: WritingOrientation = switch mode {
        case .horizontal: .horizontal
        case .verticalRightToLeft: .verticalRightToLeft
        case .verticalLeftToRight: .verticalLeftToRight
        case nil: base.font.orientation
        }
        func oriented(_ value: HBTextStyle) throws -> HBTextStyle {
            let f = value.font
            guard orientation != f.orientation else { return value }
            var result = value
            result.font = try FontRequest(descriptor: f.descriptor, size: f.size, style: f.style,
                language: f.language, script: f.script, features: f.features, orientation: orientation)
            if let object = value.attachment, (orientation == .horizontal) != (f.orientation == .horizontal) {
                result.attachment = try HBAttachment(id: object.id, advance: object.advance,
                                                    ascent: object.descent, descent: object.ascent)
            }
            return result
        }
        let input = try source.range(range, in: .utf16)
        let start = EBookLayout.lowerBound(spans.count) { spans[$0].range.bounds.upperBound > range.lowerBound }
        let styles = try spans[start...].prefix { $0.range.bounds.lowerBound < range.upperBound }.map { span in
            let overlap = span.range.bounds.clamped(to: range)
            var style = try oriented(span.style)
            if let alignment {
                var paragraph = HBParagraphStyle()
                paragraph.alignment = alignment == 0 ? .start : alignment == 1 ? .end : .center
                style.paragraph = paragraph
            }
            if var paragraph = style.paragraph {
                let limit = max(0, (extent - style.font.size) / 2)
                paragraph.headIndent = min(paragraph.headIndent, limit)
                paragraph.firstLineHeadIndent = min(paragraph.firstLineHeadIndent ?? paragraph.headIndent, limit)
                paragraph.tailIndent = min(paragraph.tailIndent, limit)
                style.paragraph = paragraph
            }
            return try HBSpan(range: source.range(overlap, in: .utf16), style: style)
        }
        return try (input, oriented(base), styles)
    }

    func setter(_ range: Range<Int>, extent: CGFloat, mode: EBookWritingMode? = nil,
                alignment: CGFloat? = nil) throws -> HBFramesetter {
        let (input, style, spans) = try input(range, extent: extent, mode: mode, alignment: alignment)
        return try HBFramesetter(fonts: fonts, input: input, defaultStyle: style, spans: spans, extent: extent)
    }

    func frame(_ range: Range<Int>, in rect: CGRect, mode: EBookWritingMode, exclusions: [CGRect]) throws -> [HBLine] {
        let extent = mode == .horizontal ? rect.width : rect.height
        let (input, style, spans) = try input(range, extent: extent, mode: mode)
        var area = CGPath(rect: rect, transform: nil)
        for exclusion in exclusions where rect.intersects(exclusion) {
            area = area.subtracting(CGPath(rect: exclusion, transform: nil))
        }
        guard !area.isEmpty, !area.boundingBoxOfPath.isEmpty else { return [] }
        return try frame(input: input, style: style, spans: spans, area: area)
    }

    func frame(_ range: Range<Int>, in area: CGPath, mode: EBookWritingMode) throws -> [HBLine] {
        let bounds = area.boundingBoxOfPath
        let (input, style, spans) = try input(range, extent: mode == .horizontal ? bounds.width : bounds.height, mode: mode)
        return try frame(input: input, style: style, spans: spans, area: area)
    }

    private func frame(input: GraphicsCore.TextRange, style: HBTextStyle, spans: [HBSpan], area: CGPath) throws -> [HBLine] {
        let path = try HBTextPath(GraphicsCG.path(area))
        return try fonts.frame(input, defaultStyle: style, spans: spans, path: path).lines
    }

    func measure(_ range: Range<Int>, extent: CGFloat, mode: EBookWritingMode = .horizontal) throws -> CGSize {
        guard !range.isEmpty else { return .zero }
        let rows = try setter(range, extent: max(1, extent), mode: mode).lines
        let inline = rows.map(\.advance).max() ?? 0
        let block = rows.last.map { (mode == .horizontal ? $0.origin.y : abs($0.origin.x))
            + (mode == .verticalRightToLeft ? $0.ascent : $0.descent) + $0.leading } ?? 0
        return mode == .horizontal ? CGSize(width: inline, height: block) : CGSize(width: block, height: inline)
    }
}

extension NSAttributedString.Key {
    static let ebookAttachmentMetrics = Self("EBook.AttachmentMetrics")
}

extension EBookHBText {
    struct SVGCell {
        let row: HBLine
        let runIndex: Int
        let glyphRange: Range<Int>
        let style: HBTextStyle
        let underline: Rect2D?
        let attributes: NSDictionary
        let axis: CGAffineTransform
        let stops: [(index: Int, offset: CGFloat)]
    }

    func svgRow(_ range: Range<Int>, nativeVertical: Bool = false, justifiedTo width: CGFloat? = nil) throws -> HBLine {
        let (input, style, spans) = try input(range, extent: .greatestFiniteMagnitude,
            mode: nativeVertical ? .verticalRightToLeft : .horizontal, alignment: 0)
        return try fonts.shapeLine(input, defaultStyle: style, spans: spans, justifiedTo: width.map { Double($0) })
    }

    /// SVG uses a horizontal local inline axis even when the page axes turn it vertically.
    func svgClusters(_ range: Range<Int>, text: NSAttributedString, vertical: Bool,
                     justifiedTo width: CGFloat?) throws -> [EBookFixedPage.PositionedText.Cluster] {
        var result: [EBookFixedPage.PositionedText.Cluster] = []
        var start = range.lowerBound
        var cursor: CGFloat = 0
        while start < range.upperBound {
            var segment = NSRange(start..<range.upperBound)
            let native = vertical && text.attribute(.ebookVertical, at: start,
                longestEffectiveRange: &segment, in: NSRange(start..<range.upperBound)) as? Bool == true
            let end = NSMaxRange(segment)
            let row = try svgRow(start..<end, nativeVertical: native,
                                 justifiedTo: segment == NSRange(range) ? width : nil)
            var leading: [Int: CGFloat] = [:], trailing: [Int: CGFloat] = [:]
            for caret in row.mapping.carets {
                let x = cursor + (native ? caret.position.y : caret.position.x)
                let index = caret.point.bounds.lowerBound
                if caret.affinity == .upstream { trailing[index] = x } else { leading[index] = x }
            }
            let fragments = Dictionary(uniqueKeysWithValues: row.fragments.compactMap { fragment in
                fragment.runIndex.map { ($0, fragment) }
            })
            for cluster in row.mapping.clusters {
                try Task.checkCancellation()
                let span = cluster.source.bounds
                guard let fragment = fragments[cluster.runIndex],
                      let a = leading[span.lowerBound], let b = trailing[span.upperBound] else { continue }
                var stops: [(Int, CGFloat)] = [(span.lowerBound, a)]
                for index in span.dropFirst() {
                    if let x = leading[index] { stops.append((index, x)) }
                }
                stops.append((span.upperBound, b))
                let attributes = text.attributes(at: span.lowerBound, effectiveRange: nil) as NSDictionary
                let box = try GraphicsCG.rect(fragment.bounds)
                var bounds = CGRect(x: min(a, b), y: box.minY, width: abs(b - a), height: box.height)
                var axis = CGAffineTransform(translationX: cursor, y: 0)
                var scale: CGFloat = 1
                if vertical {
                    if native {
                        axis = axis.rotated(by: -.pi / 2)
                        bounds.size.height = box.width
                    } else if attributes[EBookTypography.svgUprightGlyph.rawValue] as? Bool == true {
                        let center = bounds.midX
                        let em = fragment.style.font.size
                        if bounds.width > 0 { scale = em / bounds.width }
                        axis = CGAffineTransform(translationX: center, y: 0).scaledBy(x: 1 / scale, y: 1)
                            .rotated(by: -.pi / 2).translatedBy(x: cursor - center, y: -box.midY)
                        bounds.size.height = max(em, bounds.width)
                    } else {
                        axis = axis.translatedBy(x: 0, y: -box.midY)
                    }
                    bounds.origin.y = -bounds.height / 2
                }
                // The run decoration must follow this cell alone through rotation or stretching.
                let underline = try fragment.underlineBounds.map { value in
                    var rect = try GraphicsCG.rect(value)
                    if native {
                        rect.origin.y = min(a, b) - cursor
                        rect.size.height = abs(b - a)
                    } else {
                        rect.origin.x = min(a, b) - cursor
                        rect.size.width = abs(b - a)
                    }
                    return try GraphicsCG.rect(rect)
                }
                let cell = SVGCell(row: row, runIndex: cluster.runIndex, glyphRange: cluster.glyphRange,
                                   style: fragment.style, underline: underline, attributes: attributes,
                                   axis: axis, stops: stops)
                result.append(.init(range: span, bounds: bounds, hb: cell, advanceScale: scale))
            }
            cursor += row.advance
            start = end
        }
        return result.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    static func draw(_ line: HBLine, at baseline: CGPoint, in context: CGContext, cell: SVGCell? = nil) {
        try? paint(line, at: baseline, bitmapContext: context, cell: cell) { path, ink in
            context.setFillColor(try GraphicsCG.color(ink))
            context.beginPath()
            context.addPath(path)
            context.fillPath()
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
                guard range.lowerBound >= cursor, range.upperBound <= glyphRange.upperBound,
                      let letters = fonts.arabicPDFGlyphs(for: cluster.source, in: run.font) else { continue }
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
                context.textMatrix = CGAffineTransform(a: scales[i] ?? 1, b: 0, c: 0, d: 1,
                                                       tx: positions[i].x, ty: positions[i].y)
                context.showGlyphs([ids[i]], at: [.zero])
            }
        }
        context.restoreGState()
        context.textMatrix = matrix
        context.textPosition = position
    }

    /// Use the same positioned outlines for direct drawing and portable page snapshots.
    static func paint(_ line: HBLine, at baseline: CGPoint, bitmapContext: CGContext? = nil,
                      cell: SVGCell? = nil, geometryOnly: Bool = false, traceBitmap: Bool = false,
                      bitmap: (GlyphImage, CGRect) throws -> Void = { _, _ in throw EBookPageArtwork.ArtworkError.unsupported },
                      positioned: (TextBlob, Int, CGPoint) -> Void = { _, _, _ in },
                      fill: (CGPath, SRGBA) throws -> Void) throws {
        func draw(_ blob: TextBlob, index: Int, at baseline: CGPoint, style: HBTextStyle,
                  underline: Rect2D? = nil) throws {
            let fonts = blob.fonts
            let run = blob.runs[index]
            let channels = style.foreground?.channels ?? SIMD4(0, 0, 0, 1)
            guard geometryOnly || channels.w > 0 else { return }
            let ink = try SRGBA(channels.x, channels.y, channels.z, channels.w)
            let path = CGMutablePath()
            let range = cell?.glyphRange ?? run.glyphs.indices
            if let context = bitmapContext {
                recordText(blob, run: index, glyphRange: range, at: baseline, in: context)
            }
            var containsBitmap = false
            for glyph in run.glyphs[range] {
                let transform = CGAffineTransform(a: run.fontSize, b: 0, c: 0, d: run.fontSize,
                                                  tx: baseline.x + glyph.position.x, ty: baseline.y + glyph.position.y)
                if let outline = try fonts.outline(glyph.id, in: run.font) {
                    path.addPath(try GraphicsCG.path(outline), transform: transform)
                } else {
                    if geometryOnly && !traceBitmap { continue }
                    let pixels = try fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: min(128, run.fontSize))
                    let rect = try GraphicsCG.rect(pixels.emBounds).applying(transform)
                    if geometryOnly {
                        guard pixels.format == .premultipliedSRGBA8 else { continue }
                        let map = CGAffineTransform(translationX: rect.minX, y: rect.minY)
                            .scaledBy(x: rect.width / CGFloat(pixels.width), y: rect.height / CGFloat(pixels.height))
                        try pixels.bytes.withUnsafeBufferPointer { buffer in
                            guard let base = buffer.baseAddress else { return }
                            if let outline = try EBookFixedPage.BitmapGlyphClips.traceAlpha(base, width: pixels.width,
                                height: pixels.height, stride: pixels.width * 4, map: map) {
                                path.addPath(outline)
                            }
                        }
                        continue
                    }
                    guard let context = bitmapContext else {
                        try bitmap(pixels, rect)
                        containsBitmap = true
                        continue
                    }
                    guard pixels.format == .premultipliedSRGBA8,
                          let space = CGColorSpace(name: CGColorSpace.sRGB),
                          let provider = CGDataProvider(data: Data(pixels.bytes) as CFData),
                          let image = CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8,
                            bitsPerPixel: 32, bytesPerRow: pixels.width * 4, space: space,
                            bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
                    else { throw EBookPageArtwork.ArtworkError.unsupported }
                    context.saveGState()
                    context.translateBy(x: rect.minX, y: rect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(image, in: CGRect(origin: .zero, size: rect.size))
                    context.restoreGState()
                }
            }
            if !path.isEmpty {
                if !containsBitmap { positioned(blob, index, baseline) }
                try fill(path, ink)
            }
            if let underline {
                let rect = try GraphicsCG.rect(underline).offsetBy(dx: baseline.x, dy: baseline.y)
                try fill(CGPath(rect: rect, transform: nil), ink)
            }
        }
        if let cell {
            try draw(line.blob, index: cell.runIndex, at: baseline, style: cell.style, underline: geometryOnly ? nil : cell.underline)
            return
        }
        for fragment in line.fragments {
            guard let index = fragment.runIndex else { continue }
            try draw(line.blob, index: index, at: baseline, style: fragment.style, underline: fragment.underlineBounds)
        }
        // A discretionary hyphen has its own glyphs and no source character.
        for mark in line.supplements {
            let origin = CGPoint(x: baseline.x + mark.origin.x, y: baseline.y + mark.origin.y)
            let style = line.fragments.last { $0.range.bounds.upperBound == mark.source.bounds.lowerBound }?.style
                ?? line.fragments.last?.style
            guard let style else { continue }
            for index in mark.blob.runs.indices {
                try draw(mark.blob, index: index, at: origin, style: style)
            }
        }
    }
}
