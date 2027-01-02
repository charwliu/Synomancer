import Foundation
import GraphicsCore
@_spi(SVGLayout) import GraphicsCoreHB
import PublicationCore

extension EBookLayout {
    @_spi(Reader) public static func prepareSystemFonts() {
        _ = HBSystemFonts.shared
    }
}

/// Scoped to a synchronous export. Bitmap replay has no recording sink.
package enum LayoutTextRecording {
    package typealias Emit = @Sendable (TextBlob, Int, Range<Int>, Point2D, Affine2D, any BookCanvas) -> Void
    @TaskLocal package static var emit: Emit?
    @TaskLocal package static var span: (@Sendable (any BookCanvas, Bool) -> Void)?
}

enum EBookTabSize: Hashable {
    case spaces(Double), length(Double)
}

extension NSAttributedString.Key {
    static let ebookLineHeight = Self("EBookLineHeight")
    static let ebookInlineRise = Self("EBookInlineRise")
    static let ebookTabSize = Self("EBookTabSize")
    static let ebookMathInk = Self("EBook.MathInk")
    static let ebookHBFont = Self("EBookHBFont")
    static let ebookHBParagraph = Self("EBookHBParagraph")
}

final class EBookHBParagraph: NSObject {
    let style: HBParagraphStyle
    init(_ style: HBParagraphStyle) { self.style = style }
}

final class EBookHBFont: NSObject {
    let families: [String]
    let size: Double
    let weight: Int
    var bold: Bool { weight >= 600 }
    let italic: Bool
    let features: [String: Int]
    let face: FontFace?
    var metrics: FontMetrics? { face?.metrics }

    init(families: [String], size: Double, bold: Bool = false, italic: Bool = false,
         features: [String: Int] = [:], face: FontFace? = nil, weight: Int? = nil) {
        self.families = families
        self.size = size
        self.weight = weight ?? (bold ? 700 : 400)
        self.italic = italic
        self.features = features
        self.face = face
    }

    func resized(_ size: Double) -> EBookHBFont {
        EBookHBFont(families: families, size: size, bold: bold, italic: italic, features: features, face: face, weight: weight)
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
        fonts = try resources ?? HBSystemFonts.shared.fonts(for: text.string, families: families, languages: languages, embedded: embedded)
        if text.string.utf8.contains(9) {
            let space = try TextIndexMap(" ").range(0..<1, in: .utf16)
            for index in spans.indices {
                let range = spans[index].range
                guard let size = text.attribute(.ebookTabSize, at: range.bounds.lowerBound, effectiveRange: nil) as? EBookTabSize,
                      string.range(of: "\t", range: NSRange(range.bounds)).location != NSNotFound else { continue }
                var style = spans[index].style
                switch size {
                case .length(let points): style.tabInterval = points
                case .spaces(let count):
                    let blob = try fonts.shape(space, request: style.font)
                    let width = blob.runs.flatMap(\.glyphs).reduce(0.0) { $0 + abs($1.advance.x) }
                    style.tabInterval = count * width
                }
                spans[index] = HBSpan(range: range, style: style)
            }
        }
        self.spans = spans
        base = try Self.style(fallback, attributes: [:], orientation: orientation)
    }

    private static func style(_ font: EBookHBFont, attributes: [NSAttributedString.Key: Any],
                              orientation: WritingOrientation) throws -> HBTextStyle {
        let descriptor = try FontDescriptor(families: font.families, weight: Double(font.weight))
        let kern = attributes[.ebookKern] as? NSNumber
        var features = font.features
        if kern?.doubleValue == 0 { features[orientation == .horizontal ? "kern" : "vkrn"] = 0 }
        let tracking = ((attributes[.ebookTracking] as? NSNumber) ?? kern)?.doubleValue ?? 0
        // Optional ligatures would hide spacing between typographic characters.
        if tracking != 0, orientation == .horizontal {
            for tag in ["liga", "clig"] where features[tag] == nil { features[tag] = 0 }
        }
        let language = attributes[.ebookLanguage] as? String
        var style = try HBTextStyle(font: FontRequest(descriptor: descriptor, size: font.size,
            style: font.italic ? .italic : .normal, language: language?.isEmpty == false ? language : nil,
            script: nil, features: FontFeatures(features), orientation: orientation))
        style.tracking = tracking
        style.underline = (attributes[.ebookUnderline] as? NSNumber)?.boolValue == true
        if let ink = attributes[.ebookMathInk] as? SRGBA {
            style.foreground = try ColorValue(ink.components, in: .sRGB)
        } else if let color = attributes[.ebookForeground] as? RGBColor {
            style.foreground = try ColorValue(EBookPageArtwork.Builder.ink(color).components, in: .sRGB)
        }
        style.lineHeight = attributes[.ebookLineHeight] as? HBLineHeight
        style.baselineOffset = attributes[.ebookInlineRise] as? Double ?? 0
        style.paragraph = (attributes[.ebookHBParagraph] as? EBookHBParagraph)?.style
        return style
    }

    private func input(_ range: Range<Int>, extent: Double, mode: EBookWritingMode?, alignment: Double? = nil)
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
                // Cell layout owns line spacing and alignment. Preserve authored paragraph
                // insets without importing the surrounding prose's interline leading.
                var paragraph = HBParagraphStyle()
                paragraph.alignment = alignment == 0 ? .start : alignment == 1 ? .end : .center
                if let authored = style.paragraph {
                    paragraph.lastLineAlignment = authored.lastLineAlignment
                    paragraph.hyphenation = authored.hyphenation
                    paragraph.allowsWrapping = authored.allowsWrapping
                    paragraph.breakSpaces = authored.breakSpaces
                    if orientation == .horizontal {
                        paragraph.lineStrut = authored.lineStrut
                        paragraph.headIndent = authored.headIndent
                        paragraph.firstLineHeadIndent = authored.firstLineHeadIndent
                        paragraph.tailIndent = authored.tailIndent
                        if authored.alignment != .natural { paragraph.alignment = authored.alignment }
                    }
                }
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

    func setter(_ range: Range<Int>, extent: Double, mode: EBookWritingMode? = nil,
                alignment: Double? = nil) throws -> HBFramesetter {
        let (input, style, spans) = try input(range, extent: extent, mode: mode, alignment: alignment)
        return try HBFramesetter(fonts: fonts, input: input, defaultStyle: style, spans: spans, extent: extent)
    }

    func frame(_ range: Range<Int>, in rect: Rect2D, mode: EBookWritingMode, exclusions: [Rect2D]) throws -> [HBLine] {
        let extent = mode == .horizontal ? rect.size.width : rect.size.height
        let (input, style, spans) = try input(range, extent: extent, mode: mode)
        let path = try HBTextPath(rect: rect, excluding: exclusions)
        return try fonts.frame(input, defaultStyle: style, spans: spans, path: path).lines
    }

    func measure(_ range: Range<Int>, extent: Double, mode: EBookWritingMode = .horizontal) throws -> Size2D {
        guard !range.isEmpty else { return .zero }
        let rows = try setter(range, extent: max(1, extent), mode: mode).lines
        let inline = rows.map(\.advance).max() ?? 0
        let block = rows.last.map { (mode == .horizontal ? $0.origin.y : abs($0.origin.x))
            + (mode == .verticalRightToLeft ? $0.ascent : $0.descent) + $0.leading } ?? 0
        return mode == .horizontal ? Size2D(width: inline, height: block) : Size2D(width: block, height: inline)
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
        let axis: Affine2D
        let stops: [(index: Int, offset: Double)]
    }

    func svgRow(_ range: Range<Int>, nativeVertical: Bool = false, justifiedTo width: Double? = nil) throws -> HBLine {
        let (input, style, spans) = try input(range, extent: .greatestFiniteMagnitude,
            mode: nativeVertical ? .verticalRightToLeft : .horizontal, alignment: 0)
        return try fonts.shapeLine(input, defaultStyle: style, spans: spans, justifiedTo: width.map { Double($0) })
    }

    /// SVG uses a horizontal local inline axis even when the page axes turn it vertically.
    func svgClusters(_ range: Range<Int>, text: NSAttributedString, vertical: Bool,
                     justifiedTo width: Double?) throws -> [EBookFixedPage.PositionedText.Cluster] {
        var result: [EBookFixedPage.PositionedText.Cluster] = []
        var start = range.lowerBound
        var cursor: Double = 0
        while start < range.upperBound {
            var segment = NSRange(start..<range.upperBound)
            let native = vertical && text.attribute(.ebookVertical, at: start,
                longestEffectiveRange: &segment, in: NSRange(start..<range.upperBound)) as? Bool == true
            let end = NSMaxRange(segment)
            let row = try svgRow(start..<end, nativeVertical: native,
                                 justifiedTo: segment == NSRange(range) ? width : nil)
            var leading: [Int: Double] = [:], trailing: [Int: Double] = [:]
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
                var stops: [(Int, Double)] = [(span.lowerBound, a)]
                for index in span.dropFirst() {
                    if let x = leading[index] { stops.append((index, x)) }
                }
                stops.append((span.upperBound, b))
                let attributes = text.attributes(at: span.lowerBound, effectiveRange: nil) as NSDictionary
                let box = fragment.bounds
                var bounds = Rect2D(x: min(a, b), y: box.minY, width: abs(b - a), height: box.height)
                var axis = Affine2D(translationX: cursor, y: 0)
                var scale: Double = 1
                if vertical {
                    if native {
                        axis = axis.rotated(by: -.pi / 2)
                        bounds = .init(x: bounds.minX, y: bounds.minY, width: bounds.width, height: box.width)
                    } else if attributes[EBookTypography.svgUprightGlyph.rawValue] as? Bool == true {
                        let center = bounds.midX
                        let em = fragment.style.font.size
                        if bounds.width > 0 { scale = em / bounds.width }
                        axis = Affine2D(translationX: center, y: 0).scaledBy(x: 1 / scale, y: 1)
                            .rotated(by: -.pi / 2).translatedBy(x: cursor - center, y: -box.midY)
                        bounds = .init(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(em, bounds.width))
                    } else {
                        axis = axis.translatedBy(x: 0, y: -box.midY)
                    }
                    bounds = .init(x: bounds.minX, y: -bounds.height / 2, width: bounds.width, height: bounds.height)
                }
                // The run decoration must follow this cell alone through rotation or stretching.
                let underline = fragment.underlineBounds.map { value in
                    var rect = value
                    if native {
                        rect = .init(x: rect.minX, y: min(a, b) - cursor, width: rect.width, height: rect.height)
                        rect = .init(x: rect.minX, y: rect.minY, width: rect.width, height: abs(b - a))
                    } else {
                        rect = .init(x: min(a, b) - cursor, y: rect.minY, width: rect.width, height: rect.height)
                        rect = .init(x: rect.minX, y: rect.minY, width: abs(b - a), height: rect.height)
                    }
                    return rect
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

    static func draw(_ line: HBLine, at baseline: Point2D, in context: any BookCanvas, cell: SVGCell? = nil) {
        try? paint(line, at: baseline, bitmapContext: context, cell: cell) { path, ink in
            context.setFillColor(RGBColor(ink))
            context.beginPath()
            context.addPath(BookPath(path))
            context.fillPath()
        }
    }

    static func recordText(_ blob: TextBlob, run index: Int, glyphRange: Range<Int>,
                           at baseline: Point2D, transform: Affine2D = .identity, in context: any BookCanvas) {
        guard let emit = LayoutTextRecording.emit, context.width == 0 else { return }
        emit(blob, index, glyphRange, baseline, transform, context)
    }

    struct LinkPaint {
        let range: Range<Int>
        let ink: SRGBA
        let underline: Bool?
    }

    /// Use the same positioned outlines for direct drawing and portable page snapshots.
    static func paint(_ line: HBLine, at baseline: Point2D, bitmapContext: (any BookCanvas)? = nil,
                      cell: SVGCell? = nil, geometryOnly: Bool = false, traceBitmap: Bool = false,
                      paints: [LinkPaint] = [],
                      bitmap: (GlyphImage, Rect2D) throws -> Void = { _, _ in throw EBookPageArtwork.ArtworkError.unsupported },
                      positioned: (TextBlob, Int, Point2D) -> Void = { _, _, _ in },
                      fill: ([PathElement2D], SRGBA) throws -> Void) throws {
        func draw(_ blob: TextBlob, index: Int, at baseline: Point2D, style: HBTextStyle,
                  underline: Rect2D? = nil, override: SRGBA? = nil) throws {
            let fonts = blob.fonts
            let run = blob.runs[index]
            let channels = override?.components ?? style.foreground?.channels ?? SIMD4(0, 0, 0, 1)
            guard geometryOnly || channels.w > 0 else { return }
            let ink = try SRGBA(channels.x, channels.y, channels.z, channels.w)
            var path = [PathElement2D]()
            let range = cell?.glyphRange ?? run.glyphs.indices
            if let context = bitmapContext {
                recordText(blob, run: index, glyphRange: range, at: baseline, in: context)
            }
            var containsBitmap = false
            for glyph in run.glyphs[range] {
                let transform = Affine2D(a: run.fontSize, b: 0, c: 0, d: run.fontSize,
                                                  tx: baseline.x + glyph.position.x, ty: baseline.y + glyph.position.y)
                if let outline = try fonts.outline(glyph.id, in: run.font) {
                    path.appendPlaced(outline, by: transform)
                } else {
                    if geometryOnly && !traceBitmap { continue }
                    let pixels = try fonts.bitmap(glyph.id, in: run.font, pixelsPerEm: min(128, run.fontSize))
                    let box = pixels.emBounds
                    let target = Rect2D(origin: .init(x: box.origin.x * run.fontSize + transform.tx,
                                                     y: box.origin.y * run.fontSize + transform.ty),
                                        size: .init(width: box.size.width * run.fontSize, height: box.size.height * run.fontSize))
                    if !geometryOnly && bitmapContext == nil {
                        try bitmap(pixels, target)
                        containsBitmap = true
                        continue
                    }
                    let rect = target
                    if geometryOnly {
                        guard pixels.format == .premultipliedSRGBA8 else { continue }
                        let map = Affine2D(translationX: rect.minX, y: rect.minY)
                            .scaledBy(x: rect.width / Double(pixels.width), y: rect.height / Double(pixels.height))
                        try pixels.bytes.withUnsafeBufferPointer { buffer in
                            guard let base = buffer.baseAddress else { return }
                            if let outline = try EBookFixedPage.BitmapGlyphClips.traceAlpha(base, width: pixels.width,
                                height: pixels.height, stride: pixels.width * 4, map: map) {
                                path += outline.elements
                            }
                        }
                        continue
                    }
                    guard let context = bitmapContext, pixels.format == .premultipliedSRGBA8,
                          let image = RasterPixels(width: pixels.width, height: pixels.height, bytesPerRow: pixels.width * 4,
                                                   bytes: Data(pixels.bytes))
                    else { throw EBookPageArtwork.ArtworkError.unsupported }
                    context.saveGState()
                    context.translateBy(x: rect.minX, y: rect.maxY)
                    context.scaleBy(x: 1, y: -1)
                    context.draw(image, in: Rect2D(origin: .zero, size: rect.size))
                    context.restoreGState()
                }
            }
            if !path.isEmpty {
                if !containsBitmap { positioned(blob, index, baseline) }
                try fill(path, ink)
            }
            if let underline {
                let x = underline.origin.x + baseline.x, y = underline.origin.y + baseline.y
                let r = x + underline.size.width, b = y + underline.size.height
                try fill([.move(.init(x: x, y: y)), .line(.init(x: r, y: y)), .line(.init(x: r, y: b)),
                          .line(.init(x: x, y: b)), .close], ink)
            }
        }
        if let cell {
            try draw(line.blob, index: cell.runIndex, at: baseline, style: cell.style, underline: geometryOnly ? nil : cell.underline)
            return
        }
        let fragments = line.fragments
        var start = 0
        while start < fragments.count {
            let first = fragments[start]
            let paint = paints.last { $0.range.contains(first.range.bounds.lowerBound) }
            let horizontal = first.style.font.orientation == .horizontal
            func underline(_ fragment: HBFragment, _ paint: LinkPaint?) -> Rect2D? {
                guard let override = paint?.underline else { return fragment.underlineBounds }
                guard override else { return nil }
                if let rect = fragment.underlineBounds { return rect }
                guard horizontal else { return nil }
                let em = fragment.style.font.size
                return Rect2D(x: fragment.bounds.minX, y: em * 0.09, width: fragment.bounds.width, height: em * 0.05)
            }
            var end = start + 1
            var band = underline(first, paint)
            // Adjacent fonts share one underline position and weight. Preserve
            // each fragment's own advance and color, and break at undecorated text.
            if horizontal, var rect = band {
                while end < fragments.count {
                    let next = fragments[end]
                    let nextPaint = paints.last { $0.range.contains(next.range.bounds.lowerBound) }
                    guard next.style.font.orientation == .horizontal, let other = underline(next, nextPaint) else { break }
                    rect = Rect2D(x: rect.minX, y: max(rect.minY, other.minY),
                                  width: rect.width, height: max(rect.height, other.height))
                    end += 1
                }
                band = rect
            }
            for fragment in fragments[start..<end] {
                guard let index = fragment.runIndex else { continue }
                let ink = paints.last { $0.range.contains(fragment.range.bounds.lowerBound) }?.ink
                let rect = band.map { horizontal
                    ? Rect2D(x: fragment.bounds.minX, y: $0.minY, width: fragment.bounds.width, height: $0.height) : $0 }
                try draw(line.blob, index: index, at: baseline, style: fragment.style, underline: rect, override: ink)
            }
            start = end
        }
        // A discretionary hyphen has its own glyphs and no source character.
        for mark in line.supplements {
            let origin = Point2D(x: baseline.x + mark.origin.x, y: baseline.y + mark.origin.y)
            let style = line.fragments.last { $0.range.bounds.upperBound == mark.source.bounds.lowerBound }?.style
                ?? line.fragments.last?.style
            guard let style else { continue }
            for index in mark.blob.runs.indices {
                try draw(mark.blob, index: index, at: origin, style: style)
            }
        }
    }
}

extension Array where Element == PathElement2D {
    func placed(by t: Affine2D) -> Self {
        var result = Self()
        result.reserveCapacity(count)
        result.appendPlaced(self, by: t)
        return result
    }

    // Accumulate directly in the run buffer instead of allocating a transformed array per glyph.
    fileprivate mutating func appendPlaced(_ outline: Self, by t: Affine2D) {
        func place(_ p: Point2D) -> Point2D {
            .init(x: t.a * p.x + t.c * p.y + t.tx, y: t.b * p.x + t.d * p.y + t.ty)
        }
        for element in outline {
            switch element {
            case .move(let p): append(.move(place(p)))
            case .line(let p): append(.line(place(p)))
            case .quad(let a, let p): append(.quad(place(a), place(p)))
            case .cubic(let a, let b, let p): append(.cubic(place(a), place(b), place(p)))
            case .close: append(.close)
            }
        }
    }
}
