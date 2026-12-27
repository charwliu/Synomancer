import CoreText
import PDFKit
import struct PDFPageProgram.PDFSnapshotAnnotation
import struct PDFPageProgram.PDFNativeSnapshot
import struct PDFPageProgram.PDFSnapshotDrawing
import struct PDFPageProgram.PDFStampImage
import struct PDFPageProgram.PDFVectorStamp
import struct PDFPageProgram.PDFTextBoxStyle
import struct PDFPageProgram.PDFInkColor
import enum PDFPageProgram.PDFPageEdit
import enum PDFPageProgram.PDFMarkupStyle

#if os(macOS)
private typealias AnnotationColor = NSColor
private typealias AnnotationPath = NSBezierPath
private typealias AnnotationFont = NSFont
#else
private typealias AnnotationColor = UIColor
private typealias AnnotationPath = UIBezierPath
private typealias AnnotationFont = UIFont
#endif

private final class ReaderPDFStyledFreeText: PDFAnnotation {
    var rotation = 0
    var usesOriginalBounds = false

    // PDFKit may draw the same annotation on background CA threads.
    // Never change its PDF dictionary, even temporarily, from a draw callback.
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        if let page { page.transform(context, for: box) }
        let frame = ReaderPDFAnnotations.stampDrawingFrame(in: bounds, rotation: rotation, context: context)
        let background = color.cgColor
        if background.alpha > 0 {
            context.setFillColor(background)
            context.fill(frame)
        }
        guard let contents, !contents.isEmpty else { return }
        let text = usesOriginalBounds ? frame : frame.insetBy(dx: min(5, max(0, (frame.width - 1) / 2)), dy: 0)
        let layout = ReaderPDFAnnotationTextLayout(contents, font: font ?? .systemFont(ofSize: 12),
                                                  color: fontColor?.cgColor ?? CGColor(gray: 0, alpha: 1),
                                                  width: text.width)
        layout.draw(in: text, alignment: alignment, centerGlyphs: usesOriginalBounds, context: context)
    }
}

private final class ReaderPDFImageOrTypedSignature: PDFAnnotation {
    var appearance: ReaderPDFSignatureAppearance?
    var ink = CGColor(gray: 0.07, alpha: 1)
    var rotation = 0
    var tint: CGColor?

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        page?.transform(context, for: box)
        let frame = ReaderPDFAnnotations.stampDrawingFrame(in: bounds, rotation: rotation, context: context)
        let inset = min(3, min(frame.width, frame.height) / 6)
        ReaderPDFAnnotations.drawSignature(in: frame.insetBy(dx: inset, dy: inset), tint: tint, context: context) {
            appearance?.draw(in: frame.insetBy(dx: inset, dy: inset), color: ink, context: context)
        }
    }
}

private struct ReaderPDFAnnotationTextLayout {
    let lines: [(line: CTLine, baselineFromTop: CGFloat)]
    let height: CGFloat

    init(_ string: String, font: AnnotationFont, color: CGColor, width: CGFloat) {
        let ctFont = CTFontCreateWithName(font.fontName as CFString, font.pointSize, nil)
        let text = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): ctFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ])
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let fontAscent = CTFontGetAscent(ctFont)
        let fontDescent = CTFontGetDescent(ctFont)
        let fontLeading = max(0, CTFontGetLeading(ctFont))
        var lines: [(CTLine, CGFloat)] = []
        var height: CGFloat = 0
        var start = 0
        var leading: CGFloat = 0
        while start < text.length {
            let length = CTTypesetterSuggestLineBreak(typesetter, start, Double(max(1, width)))
            let count = length > 0 ? length : (string as NSString).rangeOfComposedCharacterSequence(at: start).length
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            var ascent: CGFloat = 0, descent: CGFloat = 0, lineLeading: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, &lineLeading)
            let baseline = height + leading + max(ascent, fontAscent)
            lines.append((line, baseline))
            height = baseline + max(descent, fontDescent)
            leading = max(lineLeading, fontLeading)
            start += count
        }
        if lines.isEmpty || string.last?.isNewline == true {
            height += leading + fontAscent + fontDescent
        }
        self.lines = lines
        self.height = height
    }

    func draw(in frame: CGRect, alignment: NSTextAlignment = .left, centerGlyphs: Bool = false, context: CGContext) {
        guard !frame.isEmpty else { return }
        var top = min(frame.maxY, frame.midY + height / 2)
        if centerGlyphs {
            // A fallback font's typographic descent can extend past a short
            // imported rectangle. Center visible ink, including punctuation.
            var ink = CGRect.null
            for (line, baseline) in lines {
                let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                if !bounds.isEmpty { ink = ink.union(bounds.offsetBy(dx: 0, dy: -baseline)) }
            }
            if !ink.isEmpty, ink.height <= frame.height { top = frame.midY - ink.midY }
        }
        let flush: CGFloat = alignment == .center ? 0.5 : alignment == .right ? 1 : 0
        context.clip(to: frame)
        context.textMatrix = .identity
        for (line, baseline) in lines {
            let offset = CTLineGetPenOffsetForFlush(line, flush, frame.width)
            context.textPosition = CGPoint(x: frame.minX + offset, y: top - baseline)
            CTLineDraw(line, context)
        }
    }
}

private final class ReaderPDFCalloutAnnotation: PDFAnnotation {
    var callout: ReaderPDFCallout?
    var isImported = false
    var textBounds = CGRect.zero

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let callout else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if let page { page.transform(context, for: box) }
        let ink = fontColor?.cgColor ?? CGColor(gray: 0, alpha: 1)
        let borderInk = callout.borderColor?.cgColor ?? ink
        if color.cgColor.alpha > 0 {
            context.setFillColor(color.cgColor)
            context.fill(textBounds)
        }
        context.setStrokeColor(borderInk)
        context.setFillColor(borderInk)
        context.setLineWidth(max(0.5, callout.width))
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: callout.borderLine?.dashes ?? [])
        context.addLines(between: callout.points)
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [])
        for path in ReaderPDFAnnotations.calloutArrowhead(callout) {
            context.addPath(path)
            context.drawPath(using: callout.ending == .closedArrow ? .fillStroke : .stroke)
        }
        if callout.width > 0 {
            context.setLineDash(phase: 0, lengths: callout.borderLine?.dashes ?? [])
            context.stroke(textBounds)
        }

        guard let contents, !contents.isEmpty else { return }
        let frame = textBounds.insetBy(dx: callout.textHorizontalInset(imported: isImported),
                                       dy: callout.width / 2)
        guard !frame.isEmpty else { return }
        let layout = ReaderPDFAnnotationTextLayout(contents, font: font ?? .systemFont(ofSize: 12),
                                                color: ink, width: frame.width)
        layout.draw(in: frame, context: context)
    }
}

extension ReaderPDFSignatureAppearance {
    func draw(in bounds: CGRect, color: CGColor, context: CGContext) {
        guard !bounds.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        switch self {
        case .typed(let name):
            let font = CTFontCreateWithName("SnellRoundhand" as CFString, 72, nil)
            let text = NSAttributedString(string: name, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ])
            let line = CTLineCreateWithAttributedString(text)
            let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            guard !glyphs.isEmpty else { return }
            let scale = min(bounds.width / glyphs.width, bounds.height / glyphs.height)
            context.translateBy(x: bounds.midX, y: bounds.midY)
            context.scaleBy(x: scale, y: scale)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: -glyphs.midX, y: -glyphs.midY)
            CTLineDraw(line, context)
        case .image:
            guard let image = image() else { return }
            let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            let frame = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                               width: size.width, height: size.height)
            context.draw(image, in: frame)
        }
    }
}

private final class ReaderPDFRubberStamp: PDFAnnotation {
    var stamp: ReaderPDFStamp?
    var authored: ReaderPDFAnnotations.AuthoredStamp?
    var isSignature = false
    var signatureTint: CGColor?

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let stamp else { return }
        context.saveGState()
        defer { context.restoreGState() }
        page?.transform(context, for: box)
        let frame = ReaderPDFAnnotations.stampDrawingFrame(in: bounds, rotation: stamp.rotation ?? 0, context: context)
        ReaderPDFAnnotations.drawSignature(in: frame, tint: signatureTint, context: context) {
            if let authored, !authored.annotation.bounds.isEmpty {
                let original = authored.annotation
                context.saveGState()
                context.translateBy(x: frame.minX, y: frame.minY)
                context.scaleBy(x: frame.width / original.bounds.width, y: frame.height / original.bounds.height)
                context.translateBy(x: -original.bounds.minX, y: -original.bounds.minY)
                // The source appearance draws with its own page transform.
                // Keep only the destination rotation and crop offset.
                if let source = original.page { context.concatenate(source.transform(for: box).inverted()) }
                original.draw(with: box, in: context)
                context.restoreGState()
            } else {
                var appearance = stamp
                appearance.rotation = nil
                ReaderPDFAnnotations.drawStamp(appearance, in: frame, context: context, showsFrame: !isSignature)
            }
        }
    }
}

private final class ReaderPDFStickyNote: PDFAnnotation {
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        if let page { page.transform(context, for: box) }
        ReaderPDFAnnotations.drawNoteIcon(in: bounds, fill: color.cgColor, context: context)
    }
}

private final class ReaderPDFStyledShape: PDFAnnotation {
    var shape: ReaderPDFMark.Kind = .rectangle
    var style = ReaderPDFShapeStyle()
    var endpoints: [CGPoint] = []

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        page?.transform(context, for: box)
        ReaderPDFShapeDrawing.draw(shape, style: style, bounds: bounds, endpoints: endpoints, in: context)
    }
}

private final class ReaderPDFVertexAnnotation: PDFAnnotation {
    var geometry: ReaderPDFVertexShape?
    var style = ReaderPDFShapeStyle()

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let geometry else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if let page { page.transform(context, for: box) }
        Self.paint(geometry, style: style, in: context)
    }

    static func paint(_ geometry: ReaderPDFVertexShape, style: ReaderPDFShapeStyle, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setShouldAntialias(true)
        let path = ReaderPDFAnnotations.vertexOutline(geometry, style: style)
        context.setAlpha(style.opacity)
        if geometry.closed, let fill = style.fill {
            context.setFillColor(fill.cgColor)
            context.addPath(path)
            context.fillPath()
        }
        if geometry.closed, style.pattern != .none {
            context.saveGState()
            context.addPath(path)
            context.clip()
            let color = style.stroke?.cgColor ?? CGColor(gray: 0, alpha: 1)
            ReaderPDFShapeDrawing.drawPattern(style.pattern, rotation: style.patternRotation, color: color,
                                              in: path.boundingBoxOfPath, context: context)
            context.restoreGState()
        }
        if let stroke = style.stroke {
            context.setStrokeColor(stroke.cgColor)
            context.setLineWidth(style.width)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            context.setLineDash(phase: 0, lengths: style.line.dashes)
            context.addPath(path)
            context.strokePath()
        }
    }
}

private final class ReaderPDFStyledPen: PDFAnnotation {
    var style = ReaderPDFPenStyle()
    var strokes: [[CGPoint]] = []

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        if let page { page.transform(context, for: box) }
        let nativeBorder = border
        var effectiveStyle = style
        effectiveStyle.color = ReaderPDFAnnotations.components(color)
        effectiveStyle.opacity = 1
        effectiveStyle.width = nativeBorder?.lineWidth ?? style.width
        let dashes = nativeBorder?.style == .dashed
            ? (nativeBorder?.dashPattern as? [NSNumber] ?? []).map { CGFloat($0.doubleValue) } : []
        ReaderPDFPenDrawing.draw(strokes, style: effectiveStyle, in: context, dashPattern: dashes)
    }
}

private final class ReaderPDFWavyUnderline: PDFAnnotation {
    var regions: [CGRect] = []
    var pageQuadrilaterals: [CGPoint] = []

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        if let page { page.transform(context, for: box) }
        context.setStrokeColor(color.cgColor)
        context.setLineCap(.round)
        for region in regions {
            let wave = ReaderPDFUnderlineWave(region: region)
            context.setLineWidth(wave.stroke)
            context.addPath(wave.path)
            context.strokePath()
        }
    }
}

private struct ReaderPDFUnderlineWave {
    let path: CGPath
    let stroke: CGFloat

    init(region: CGRect) {
        stroke = min(0.6, min(region.width, region.height) / 4)
        let amplitude = min(0.75, region.height / 5)
        let left = region.minX + stroke / 2
        let width = region.width - stroke
        // Text quadrilaterals include the space below the glyphs.
        let inset = min(0.75, region.height * 0.055)
        let baseline = region.minY + inset - stroke / 2 - amplitude
        let waves = max(1, Int(min(128, width / 6).rounded()))
        let period = width / CGFloat(waves)
        let segments = waves * 2
        let wave = CGMutablePath()
        wave.move(to: CGPoint(x: left, y: baseline))
        for index in 0..<segments {
            let x = left + CGFloat(index) * period / 2
            let peak = (index.isMultiple(of: 2) ? 1 : -1) * amplitude * 4 / 3
            wave.addCurve(to: CGPoint(x: x + period / 2, y: baseline),
                          control1: CGPoint(x: x + period / 6, y: baseline + peak),
                          control2: CGPoint(x: x + period / 3, y: baseline + peak))
        }
        path = wave
    }

    var paintedBounds: CGRect { path.boundingBoxOfPath.insetBy(dx: -stroke / 2, dy: -stroke / 2) }
}

enum ReaderPDFPenDrawing {
    static func draw(_ paths: [[CGPoint]], style: ReaderPDFPenStyle, in context: CGContext,
                     dashPattern: [CGFloat] = []) {
        context.saveGState()
        defer { context.restoreGState() }
        let color = style.color?.cgColor ?? CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        context.setAlpha(style.opacity * color.alpha)
        if style.opacity * color.alpha < 1 { context.beginTransparencyLayer(auxiliaryInfo: nil) }
        defer { if style.opacity * color.alpha < 1 { context.endTransparencyLayer() } }
        context.setStrokeColor(color.copy(alpha: 1) ?? color)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: dashPattern)
        for points in paths where points.count >= 2 {
            context.setLineWidth(style.width)
            context.move(to: points[0])
            if points.count == 2 {
                if points[0] == points[1] {
                    let radius = style.width / 2
                    context.setFillColor(color.copy(alpha: 1) ?? color)
                    context.fillEllipse(in: CGRect(x: points[0].x - radius, y: points[0].y - radius,
                                                  width: style.width, height: style.width))
                    context.beginPath()
                    continue
                }
                context.addLine(to: points[1])
                context.strokePath()
                continue
            }
            let last = points.count - 1
            for index in 0..<last {
                let end = points[index + 1]
                let controls = curveControls(in: points, from: index)
                context.addCurve(to: end, control1: controls.first, control2: controls.second)
                if style.variableWidth {
                    let progress = (CGFloat(index) + 0.5) / CGFloat(last)
                    context.setLineWidth(style.width * (0.5 + 0.5 * sin(progress * .pi)))
                    context.strokePath()
                    context.move(to: end)
                }
            }
            if !style.variableWidth { context.strokePath() }
            else { context.beginPath() }
        }
    }

    static func contains(_ point: CGPoint, in strokes: [[CGPoint]], width: CGFloat) -> Bool {
        let path = CGMutablePath()
        for points in strokes where points.count >= 2 {
            if let first = points.first, points.allSatisfy({ $0 == first }) {
                if hypot(point.x - first.x, point.y - first.y) <= width / 2 { return true }
                continue
            }
            path.move(to: points[0])
            if points.count == 2 {
                path.addLine(to: points[1])
                continue
            }
            for index in 0..<(points.count - 1) {
                let controls = curveControls(in: points, from: index)
                path.addCurve(to: points[index + 1], control1: controls.first, control2: controls.second)
            }
        }
        return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
    }

    /// Fill the stroke outlines together to avoid dark seams at pressure changes.
    static func outlines(_ paths: [[CGPoint]], width: CGFloat, variable: Bool) -> CGPath {
        let result = CGMutablePath()
        for points in paths where points.count > 1 {
            if points.allSatisfy({ $0 == points[0] }) {
                result.addEllipse(in: CGRect(x: points[0].x - width / 2, y: points[0].y - width / 2,
                                             width: width, height: width))
                continue
            }
            let curve = CGMutablePath()
            curve.move(to: points[0])
            let last = points.count - 1
            for index in 0..<last {
                let handles = curveControls(in: points, from: index)
                let segment = variable && last > 1 ? CGMutablePath() : curve
                if segment !== curve { segment.move(to: points[index]) }
                segment.addCurve(to: points[index + 1], control1: handles.first, control2: handles.second)
                if segment !== curve {
                    let t = (CGFloat(index) + 0.5) / CGFloat(last)
                    result.addPath(segment.copy(strokingWithWidth: width * (0.5 + 0.5 * sin(t * .pi)),
                                                lineCap: .round, lineJoin: .round, miterLimit: 1))
                }
            }
            if !variable || last == 1 {
                result.addPath(curve.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1))
            }
        }
        return result
    }

    private static func curveControls(in points: [CGPoint], from index: Int) -> (first: CGPoint, second: CGPoint) {
        let start = points[index]
        let end = points[index + 1]
        let previous = points[max(0, index - 1)]
        let next = points[min(points.count - 1, index + 2)]
        let first = CGPoint(x: start.x + (end.x - previous.x) / 6,
                            y: start.y + (end.y - previous.y) / 6)
        let second = CGPoint(x: end.x + (start.x - next.x) / 6,
                             y: end.y + (start.y - next.y) / 6)
        return (first, second)
    }
}

enum ReaderPDFShapeDrawing {
    static func style(for mark: ReaderPDFMark, stroke: ReaderPDFAnnotationStyle.Color?) -> ReaderPDFShapeStyle {
        if let style = mark.shapeStyle { return style }
        let native = mark.nativeStyle
        let width = min(24, max(0.5, native?.lineWidth ?? 2))
        let line = ReaderPDFShapeStyle.Line.allCases.first { $0.dashes == native?.dashPattern }
            ?? (native?.borderStyle == PDFBorderStyle.dashed.rawValue ? .dashed : .solid)
        let hasStart = native?.startLine.map { $0 != PDFLineStyle.none.rawValue } ?? false
        let hasEnd = native?.endLine.map { $0 != PDFLineStyle.none.rawValue } ?? true
        return ReaderPDFShapeStyle(width: width, line: line,
                                   ends: hasStart ? .doubleArrow : hasEnd ? .arrow : .none,
                                   stroke: native?.lineWidth == 0 ? nil : stroke, fill: native?.interiorColor)
    }

    static func contains(_ point: CGPoint, in mark: ReaderPDFMark, tolerance: CGFloat) -> Bool {
        let bounds = mark.bounds
        guard bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { return false }
        let width = mark.shapeStyle?.width ?? mark.nativeStyle?.lineWidth ?? 2
        if mark.kind == .arrow {
            guard let endpoints = mark.paths?.first, endpoints.count == 2 else { return false }
            let line = CGMutablePath()
            line.move(to: endpoints[0])
            line.addLine(to: endpoints[1])
            let ends = style(for: mark, stroke: nil).ends
            let heads = arrowheads(endpoints, ends: ends, width: width)
            if heads.contains(where: { $0.contains(point) }) { return true }
            for head in heads { line.addPath(head) }
            return line.copy(strokingWithWidth: width + 2 * tolerance, lineCap: .round, lineJoin: .round,
                             miterLimit: 1).contains(point)
        }
        // Respect the oval's outline so a click in a corner can still select text or a different mark.
        if mark.kind == .ellipse {
            return CGPath(ellipseIn: bounds.insetBy(dx: -tolerance, dy: -tolerance), transform: nil).contains(point)
        }
        return mark.kind == .rectangle
    }

    static func draw(_ kind: ReaderPDFMark.Kind, style: ReaderPDFShapeStyle, bounds: CGRect,
                     endpoints: [CGPoint], in context: CGContext) {
        guard !bounds.isEmpty else { return }
        context.saveGState()
        context.setAlpha(style.opacity)
        defer { context.restoreGState() }
        let path = outline(kind, style: style, bounds: bounds, endpoints: endpoints)
        guard !path.isEmpty else { return }
        if kind != .arrow {
            if let fill = style.fill {
                context.setFillColor(fill.cgColor)
                context.addPath(path)
                context.fillPath()
            }
            if style.pattern != .none {
                context.saveGState()
                context.addPath(path)
                context.clip()
                let hatchColor = (style.stroke?.cgColor ?? CGColor(gray: 0, alpha: 1)).copy(alpha: 0.3)
                    ?? CGColor(gray: 0, alpha: 0.3)
                drawPattern(style.pattern, rotation: style.patternRotation, color: hatchColor,
                            in: path.boundingBoxOfPath, context: context)
                context.restoreGState()
            }
        }
        guard let stroke = style.stroke else { return }
        let heads = kind == .arrow ? arrowheads(endpoints, ends: style.ends, width: style.width) : []
        let color = stroke.cgColor
        if !heads.isEmpty {
            // Composite the shaft and heads together so their overlap has the same opacity.
            context.setAlpha(style.opacity * color.alpha)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        let paint = heads.isEmpty ? color : color.copy(alpha: 1) ?? color
        context.setStrokeColor(paint)
        context.setLineWidth(style.width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: style.line.dashes.map { $0 * max(1, style.width / 2) })
        if style.line == .scalloped && !(kind == .rectangle && style.cloud != nil) {
            let intensity = style.cloud.map { 1 + $0.intensity / 2 } ?? 1
            let spacing = max(4, style.width * 2 * intensity, max(bounds.width, bounds.height) / 120)
            context.addPath(scallopedBorder(kind, bounds: path.boundingBox, endpoints: endpoints, spacing: spacing))
        } else {
            context.addPath(path)
        }
        context.strokePath()
        if !heads.isEmpty {
            context.setLineDash(phase: 0, lengths: [])
            context.setFillColor(paint)
            for head in heads {
                context.addPath(head)
                context.drawPath(using: .fillStroke)
            }
            context.endTransparencyLayer()
        }
    }

    static func outline(_ kind: ReaderPDFMark.Kind, style: ReaderPDFShapeStyle,
                        bounds: CGRect, endpoints: [CGPoint]) -> CGPath {
        let path: CGPath
        if kind == .arrow {
            guard endpoints.count == 2 else { return CGMutablePath() }
            let line = CGMutablePath()
            line.move(to: endpoints[0])
            line.addLine(to: endpoints[1])
            path = line
        } else {
            let inset = min(style.width / 2, min(bounds.width, bounds.height) / 4)
            let interior = style.line == .scalloped && style.cloud != nil
                ? cloudRectangle(in: bounds, style: style) : bounds.insetBy(dx: inset, dy: inset)
            if style.line == .scalloped && style.cloud != nil && kind == .rectangle {
                let corners = [CGPoint(x: interior.minX, y: interior.minY), CGPoint(x: interior.maxX, y: interior.minY),
                               CGPoint(x: interior.maxX, y: interior.maxY), CGPoint(x: interior.minX, y: interior.maxY)]
                let spacing = max(5, style.width * 2 * (1 + (style.cloud?.intensity ?? 2) / 2))
                path = cloudPath(corners, spacing: min(spacing, min(interior.width, interior.height)))
            } else {
                path = kind == .ellipse ? CGPath(ellipseIn: interior, transform: nil) : CGPath(rect: interior, transform: nil)
            }
        }
        return path
    }

    static func cloudRectangle(in bounds: CGRect, style: ReaderPDFShapeStyle) -> CGRect {
        let padding = style.width * 3 + 2
        let insets = style.cloud?.insets ?? Array(repeating: padding, count: 4)
        let left = min(insets[0], bounds.width / 3)
        let bottom = min(insets[1], bounds.height / 3)
        let right = min(insets[2], bounds.width / 3)
        let top = min(insets[3], bounds.height / 3)
        return CGRect(x: bounds.minX + left, y: bounds.minY + bottom,
                      width: bounds.width - left - right, height: bounds.height - top - bottom)
    }

    static func cloudPath(_ points: [CGPoint], spacing: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        let area = points.indices.reduce(CGFloat.zero) { sum, i in
            let a = points[i], b = points[(i + 1) % points.count]
            return sum + a.x * b.y - a.y * b.x
        }
        let sign: CGFloat = area < 0 ? -1 : 1
        path.move(to: first)
        for index in points.indices {
            let a = points[index], b = points[(index + 1) % points.count]
            let dx = b.x - a.x, dy = b.y - a.y
            let count = max(1, min(40, Int(ceil(hypot(dx, dy) / spacing))))
            for step in 0..<count {
                let t = CGFloat(step) / CGFloat(count), u = CGFloat(step + 1) / CGFloat(count)
                let end = CGPoint(x: a.x + dx * u, y: a.y + dy * u)
                let lobe = (u - t) * sign * 0.67
                let firstControl = CGPoint(x: a.x + dx * t - dx * (u - t) * 0.08 + dy * lobe,
                                           y: a.y + dy * t - dy * (u - t) * 0.08 - dx * lobe)
                let lastControl = CGPoint(x: end.x + dx * (u - t) * 0.08 + dy * lobe,
                                          y: end.y + dy * (u - t) * 0.08 - dx * lobe)
                path.addCurve(to: end, control1: firstControl, control2: lastControl)
            }
        }
        path.closeSubpath()
        return path
    }

    static func scallopedBorder(_ kind: ReaderPDFMark.Kind, bounds: CGRect, endpoints: [CGPoint],
                                spacing: CGFloat) -> CGPath {
        let path = CGMutablePath()
        func scallops(length: CGFloat, point: (CGFloat) -> CGPoint) {
            let count = max(1, Int(ceil(length / spacing)))
            path.move(to: point(0))
            for segment in 0..<count {
                let start = point(CGFloat(segment) / CGFloat(count))
                let end = point(CGFloat(segment + 1) / CGFloat(count))
                let control = CGPoint(x: (start.x + end.x + start.y - end.y) / 2,
                                      y: (start.y + end.y + end.x - start.x) / 2)
                path.addQuadCurve(to: end, control: control)
            }
        }
        func edge(_ start: CGPoint, _ end: CGPoint) {
            scallops(length: hypot(end.x - start.x, end.y - start.y)) { t in
                CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            }
        }
        switch kind {
        case .ellipse:
            scallops(length: .pi * (bounds.width + bounds.height) / 2) { t in
                CGPoint(x: bounds.midX + bounds.width / 2 * cos(t * 2 * .pi),
                        y: bounds.midY + bounds.height / 2 * sin(t * 2 * .pi))
            }
        case .arrow:
            if endpoints.count == 2 { edge(endpoints[0], endpoints[1]) }
        default:
            let corners = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                           CGPoint(x: bounds.maxX, y: bounds.maxY), CGPoint(x: bounds.minX, y: bounds.maxY)]
            for index in corners.indices { edge(corners[index], corners[(index + 1) % corners.count]) }
        }
        return path
    }

    static func arrowheads(_ endpoints: [CGPoint], ends: ReaderPDFShapeStyle.Ends, width: CGFloat) -> [CGPath] {
        guard ends != .none, endpoints[0] != endpoints[1] else { return [] }
        let forward = arrowhead(from: endpoints[0], to: endpoints[1], width: width)
        return ends == .doubleArrow ? [forward, arrowhead(from: endpoints[1], to: endpoints[0], width: width)] : [forward]
    }

    private static func arrowhead(from start: CGPoint, to end: CGPoint, width: CGFloat) -> CGPath {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let length = min(max(4, width * 3), hypot(end.x - start.x, end.y - start.y) / 3)
        let path = CGMutablePath()
        path.move(to: end)
        for turn in [-CGFloat.pi / 6, .pi / 6] {
            path.addLine(to: CGPoint(x: end.x - length * cos(angle + turn), y: end.y - length * sin(angle + turn)))
        }
        path.closeSubpath()
        return path
    }

    static func drawPattern(_ pattern: ReaderPDFShapeStyle.Pattern, rotation: Int?, color: CGColor,
                            in rect: CGRect, context: CGContext) {
        context.setFillColor(color)
        context.setStrokeColor(color)
        if pattern == .weave, let rgbSpace = CGColorSpace(name: CGColorSpace.sRGB),
           let space = CGColorSpace(patternBaseSpace: rgbSpace) {
            var callbacks = CGPatternCallbacks(version: 0, drawPattern: { _, context in
                context.setLineWidth(0.5)
                for i in 1...4 {
                    let offset = 2.1 + CGFloat(i - 1) * 2.6
                    context.move(to: CGPoint(x: offset, y: 0))
                    context.addLine(to: CGPoint(x: offset, y: 12))
                    context.move(to: CGPoint(x: 12 + offset, y: 12))
                    context.addLine(to: CGPoint(x: 12 + offset, y: 24))
                    context.move(to: CGPoint(x: 12, y: offset))
                    context.addLine(to: CGPoint(x: 24, y: offset))
                    context.move(to: CGPoint(x: 0, y: 12 + offset))
                    context.addLine(to: CGPoint(x: 12, y: 12 + offset))
                }
                context.strokePath()
            }, releaseInfo: nil)
            let angle = CGFloat(rotation ?? 0) * .pi / 180
            if let tile = CGPattern(info: nil, bounds: CGRect(x: 0, y: 0, width: 24, height: 24),
                                    matrix: CGAffineTransform(rotationAngle: angle),
                                    xStep: 24, yStep: 24, tiling: .constantSpacing, isColored: false, callbacks: &callbacks),
               let rgb = color.converted(to: rgbSpace, intent: .defaultIntent, options: nil),
               var components = rgb.components {
                context.setFillColorSpace(space)
                context.setFillPattern(tile, colorComponents: &components)
                context.fill(rect)
                return
            }
        }
        guard let rotation, rotation != 0 else {
            drawPattern(pattern, in: rect, context: context)
            return
        }
        let radius = hypot(rect.width, rect.height) / 2
        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: CGFloat(rotation) * .pi / 180)
        drawPattern(pattern, in: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius), context: context)
    }

    static func drawPattern(_ pattern: ReaderPDFShapeStyle.Pattern, in rect: CGRect, context: CGContext) {
        context.setLineWidth(0.65)
        context.addPath(patternPath(pattern, in: rect))
        if pattern == .dots || pattern == .stipple { context.fillPath() } else { context.strokePath() }
    }

    static func patternPath(_ pattern: ReaderPDFShapeStyle.Pattern, in rect: CGRect, rotation: Int = 0) -> CGPath {
        if rotation != 0 {
            let radius = hypot(rect.width, rect.height) / 2
            let box = CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius)
            var matrix = CGAffineTransform(translationX: rect.midX, y: rect.midY).rotated(by: CGFloat(rotation) * .pi / 180)
            return patternPath(pattern, in: box).copy(using: &matrix) ?? CGMutablePath()
        }
        let path = CGMutablePath()
        let gap = max(8, max(rect.width, rect.height) / 70)
        switch pattern {
        case .none: break
        case .grid:
            for x in stride(from: rect.minX, through: rect.maxX, by: gap) {
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
            for y in stride(from: rect.minY, through: rect.maxY, by: gap) {
                path.move(to: CGPoint(x: rect.minX, y: y))
                path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
        case .weave:
            let tile = 3 * gap
            for x in stride(from: rect.minX, through: rect.maxX, by: tile) {
                for y in stride(from: rect.minY, through: rect.maxY, by: tile) {
                    for index in 1...4 {
                        let d = CGFloat(index) * tile / 10
                        for origin in [CGPoint(x: x, y: y), CGPoint(x: x + tile / 2, y: y + tile / 2)] {
                            path.move(to: CGPoint(x: origin.x + d, y: origin.y))
                            path.addLine(to: CGPoint(x: origin.x + d, y: origin.y + tile / 2))
                        }
                        path.move(to: CGPoint(x: x + tile / 2, y: y + d))
                        path.addLine(to: CGPoint(x: x + tile, y: y + d))
                        path.move(to: CGPoint(x: x, y: y + tile / 2 + d))
                        path.addLine(to: CGPoint(x: x + tile / 2, y: y + tile / 2 + d))
                    }
                }
            }
        case .dots, .stipple:
            for (row, y) in stride(from: rect.minY, through: rect.maxY, by: gap).enumerated() {
                let offset = pattern == .stipple && !row.isMultiple(of: 2) ? gap / 2 : 0
                for x in stride(from: rect.minX + offset, through: rect.maxX, by: gap) {
                    path.addEllipse(in: CGRect(x: x, y: y, width: 1.6, height: 1.6))
                }
            }
        case .diagonal, .crosshatch:
            for x in stride(from: rect.minX - rect.height, through: rect.maxX, by: gap) {
                path.move(to: CGPoint(x: x, y: rect.minY))
                path.addLine(to: CGPoint(x: x + rect.height, y: rect.maxY))
                if pattern == .crosshatch {
                    path.move(to: CGPoint(x: x + rect.height, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                }
            }
        }
        return path
    }
}

enum ReaderPDFAnnotations {
    static let originalVersion = 1
    private static let squigglySubtype = PDFAnnotationSubtype(rawValue: "/Squiggly")

    fileprivate static func drawSignature(in bounds: CGRect, tint: CGColor?, context: CGContext, draw: () -> Void) {
        guard let tint else { draw(); return }
        context.saveGState()
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        draw()
        context.setBlendMode(.sourceIn)
        context.setFillColor(tint)
        context.fill(bounds)
        context.endTransparencyLayer()
        context.restoreGState()
    }

    static func squigglyQuadrilaterals(_ annotation: PDFAnnotation) -> [CGPoint] {
        if let wave = annotation as? ReaderPDFWavyUnderline { return wave.pageQuadrilaterals }
        return (annotation.quadrilateralPoints ?? []).map {
            pagePoint(point(from: $0), in: annotation.bounds)
        }
    }

    static func geometryProperties(for annotation: PDFAnnotation) -> [String: String]? {
        func number(_ value: CGFloat) -> String {
            String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
        }
        func array(_ values: [CGFloat]) -> String { "[" + values.map(number).joined(separator: " ") + "]" }
        func coordinates(_ points: [CGPoint]) -> String { array(points.flatMap { [$0.x, $0.y] }) }
        func insets(_ inner: CGRect, in outer: CGRect) -> String {
            array([inner.minX - outer.minX, inner.minY - outer.minY, outer.maxX - inner.maxX, outer.maxY - inner.maxY])
        }
        if let annotation = annotation as? ReaderPDFCalloutAnnotation, let callout = annotation.callout {
            let dash = callout.borderLine?.dashes ?? []
            let line = dash.isEmpty ? "" : " /S /D /D \(array(dash))"
            var fields = ["IT": "/FreeTextCallout", "CL": coordinates(callout.points), "LE": "/" + callout.ending.rawValue,
                          "RD": insets(annotation.textBounds, in: annotation.bounds), "BS": "<< /W \(number(callout.width))\(line) >>"]
            if let border = callout.borderColor { fields["SynomancerBorderColor"] = array([border.red, border.green, border.blue, border.alpha]) }
            let background = components(annotation.color).flatMap { $0.alpha > 0 ? [$0.red, $0.green, $0.blue] : nil } ?? []
            fields["C"] = array(background)
            return fields
        }
        if let annotation = annotation as? ReaderPDFVertexAnnotation, let geometry = annotation.geometry {
            let style = annotation.style
            var fields = ["Subtype": geometry.closed ? "/Polygon" : "/PolyLine", "Vertices": coordinates(geometry.points),
                          "CA": number(style.opacity), "C": array(style.stroke.map { [$0.red, $0.green, $0.blue] } ?? [])]
            let dash = style.line.dashes.isEmpty ? "" : " /S /D /D \(array(style.line.dashes))"
            fields["BS"] = "<< /W \(number(style.width))\(dash) >>"
            if geometry.closed {
                fields["IC"] = array(style.fill.map { [$0.red, $0.green, $0.blue] } ?? [])
                if style.line == .scalloped { fields["BE"] = "<< /S /C /I \(number(style.cloud?.intensity ?? 2)) >>" }
                if geometry.isFreeformCloud == true { fields["SynomancerFreeformCloud"] = "true" }
                if let hatch = hatchingName(style) { fields["ReaddleHatchingType"] = "/" + hatch }
                if style.pattern != .none { fields["SynomancerHatch"] = "/" + style.pattern.rawValue }
                if let angle = style.patternRotation { fields["SynomancerHatchRotation"] = String(angle) }
            }
            return fields
        }
        if let annotation = annotation as? ReaderPDFStyledShape, annotation.style.line == .scalloped,
           let cloud = annotation.style.cloud, annotation.shape != .arrow {
            let style = annotation.style
            var fields = ["BE": "<< /S /C /I \(number(cloud.intensity)) >>",
                          "RD": insets(ReaderPDFShapeDrawing.cloudRectangle(in: annotation.bounds, style: style), in: annotation.bounds),
                          "CA": number(style.opacity), "C": array(style.stroke.map { [$0.red, $0.green, $0.blue] } ?? []),
                          "IC": array(style.fill.map { [$0.red, $0.green, $0.blue] } ?? [])]
            if let hatch = hatchingName(style) { fields["ReaddleHatchingType"] = "/" + hatch }
            if style.pattern != .none { fields["SynomancerHatch"] = "/" + style.pattern.rawValue }
            if let angle = style.patternRotation { fields["SynomancerHatchRotation"] = String(angle) }
            return fields
        }
        return nil
    }

    #if os(macOS)
    static func stampPreview(for mark: ReaderPDFMark, on page: PDFPage, authored: AuthoredStamp?,
                             maximumSide: CGFloat = 460) -> CGImage? {
        annotationPreview(for: mark, on: page, authored: authored, maximumSide: maximumSide)
    }
    #endif

    static func annotationPreview(for mark: ReaderPDFMark, on page: PDFPage, authored: AuthoredStamp?,
                                  maximumSide: CGFloat = 1024) -> CGImage? {
        guard let appearance = annotation(for: mark, on: page, authoredStamp: authored),
              appearance.bounds.width > 0, appearance.bounds.height > 0 else { return nil }
        let bounds = appearance.bounds
        let rotation = page.rotation
        let scale = maximumSide / max(bounds.width, bounds.height)
        let sideways = !rotation.isMultiple(of: 180)
        let width = Int(ceil((sideways ? bounds.height : bounds.width) * scale))
        let height = Int(ceil((sideways ? bounds.width : bounds.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.scaleBy(x: scale, y: scale)
        context.rotate(by: -CGFloat(rotation) * .pi / 180)
        context.translateBy(x: -bounds.midX, y: -bounds.midY)
        appearance.draw(with: .cropBox, in: context)
        return context.makeImage()
    }

    static func movedNoteBounds(_ bounds: CGRect, from start: CGPoint, to end: CGPoint, in page: CGRect) -> CGRect {
        let width = min(bounds.width, page.width)
        let height = min(bounds.height, page.height)
        let x = max(page.minX, min(bounds.minX + end.x - start.x, page.maxX - width))
        let y = max(page.minY, min(bounds.minY + end.y - start.y, page.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    static func transformingDrawing(_ mark: ReaderPDFMark, to bounds: CGRect) -> ReaderPDFMark? {
        guard mark.hasDrawingHandles, !mark.bounds.isEmpty, !bounds.isEmpty else { return nil }
        var updated = mark
        updated.bounds = bounds
        if var callout = mark.callout?.attached(to: mark.bounds) {
            let delta = CGPoint(x: bounds.minX - mark.bounds.minX, y: bounds.minY - mark.bounds.minY)
            for (index, point) in callout.points.enumerated() {
                callout.movePoint(index, to: CGPoint(x: point.x + delta.x, y: point.y + delta.y))
            }
            updated.callout = callout
        }
        if var shape = mark.vertexShape {
            let dx = bounds.minX - mark.bounds.minX
            let dy = bounds.minY - mark.bounds.minY
            shape.points = shape.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            updated.vertexShape = shape
        }
        updated.paths = mark.paths?.map { path in
            path.map { point in
                let x = (point.x - mark.bounds.minX) / mark.bounds.width
                let y = (point.y - mark.bounds.minY) / mark.bounds.height
                return CGPoint(x: min(bounds.maxX, bounds.minX + x * bounds.width),
                               y: min(bounds.maxY, bounds.minY + y * bounds.height))
            }
        }
        return updated.hasValidGeometry ? updated : nil
    }

    static func movingDrawing(_ mark: ReaderPDFMark, from origin: CGPoint, to destination: CGPoint,
                              in page: CGRect) -> ReaderPDFMark? {
        let footprint = drawingBounds(for: mark)
        let moved = movedNoteBounds(footprint, from: origin, to: destination, in: page)
        return transformingDrawing(mark, to: mark.bounds.offsetBy(dx: moved.minX - footprint.minX, dy: moved.minY - footprint.minY))
    }

    static func positionCallout(_ style: ReaderPDFCallout, around bounds: CGRect, in page: CGRect) -> ReaderPDFCallout {
        let x = bounds.minX
        let y = bounds.midY - page.minY > page.maxY - bounds.midY
            ? max(page.minY, bounds.midY - 24) : min(page.maxY, bounds.midY + 24)
        func horizontal(_ offset: CGFloat) -> CGFloat {
            x - page.minX >= 16 ? max(page.minX, x - offset) : min(page.maxX, x + offset)
        }
        var result = style
        result.tip = CGPoint(x: horizontal(60), y: y)
        result.knee = CGPoint(x: horizontal(27), y: x - page.minX >= 16 ? bounds.midY : y)
        result.attachment = CGPoint(x: x, y: bounds.midY)
        return result
    }

    static func resizingCallout(_ mark: ReaderPDFMark, by deltaX: CGFloat, fromMinimum: Bool,
                                in page: CGRect) -> ReaderPDFMark? {
        guard let callout = mark.callout else { return nil }
        guard deltaX != 0 else { return mark }
        let bounds = resizedTextBounds(mark.bounds, on: page, outwardBy: fromMinimum ? -deltaX : deltaX,
                                       sideways: false, fromMinimum: fromMinimum,
                                       minimumWidth: max(24, callout.width + 10))
        guard bounds != mark.bounds else { return mark }
        var updated = mark
        updated.bounds = bounds
        updated.callout = callout.attached(to: bounds)
        fitCalloutText(&updated, in: page)
        return updated.hasValidGeometry ? updated : nil
    }

    static func fitCalloutText(_ mark: inout ReaderPDFMark, in page: CGRect) {
        guard var callout = mark.callout?.attached(to: mark.bounds), !mark.bounds.isEmpty, !page.isEmpty else { return }
        let style = mark.textStyle ?? ReaderPDFTextStyle()
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) } ?? .systemFont(ofSize: style.size)
        let ink = style.foreground?.cgColor ?? CGColor(gray: 0, alpha: 1)
        let layout = ReaderPDFAnnotationTextLayout(mark.contents, font: font, color: ink,
                                                width: mark.bounds.width - 2 * callout.textHorizontalInset(imported: mark.nativeOriginID != nil))
        let height = min(page.height, max(16, ceil(layout.height) + callout.width + 6))
        let top = min(page.maxY, max(mark.bounds.maxY, page.minY + height))
        let newBounds = CGRect(x: mark.bounds.minX, y: top - height, width: mark.bounds.width, height: height)
        let position = (callout.attachment.y - mark.bounds.minY) / mark.bounds.height
        if newBounds != mark.bounds {
            callout.attachment.y = newBounds.minY + position * height
        }
        mark.bounds = newBounds
        mark.callout = callout
    }

    static func drawCalloutPreview(_ geometry: ReaderPDFCallout, style: ReaderPDFTextStyle, size: CGSize,
                                   in context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        let width = min(size.width * 0.66, max(70, style.size * 3.8 + geometry.width))
        let height = min(size.height * 0.63, max(32, style.size * 1.4 + geometry.width))
        let frame = CGRect(x: (size.width - width) / 2, y: size.height - height - 9, width: width, height: height)
        var leader = geometry
        leader.attachment = CGPoint(x: frame.minX, y: frame.midY)
        leader.knee = CGPoint(x: frame.minX - 12, y: 16)
        leader.tip = CGPoint(x: max(9, frame.minX - 25), y: 16)
        let annotation = ReaderPDFCalloutAnnotation(bounds: frame, forType: .freeText, withProperties: nil)
        annotation.callout = leader
        annotation.textBounds = frame
        annotation.contents = String(appLocalized: "Sample")
        annotation.font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) } ?? .systemFont(ofSize: style.size)
        annotation.fontColor = style.foreground.map { AnnotationColor(cgColor: $0.cgColor) ?? .black } ?? .black
        annotation.color = style.background.map { AnnotationColor(cgColor: $0.cgColor) ?? .clear } ?? .clear
        annotation.draw(with: .cropBox, in: context)
    }

    static func movingDrawingEndpoint(_ mark: ReaderPDFMark, at index: Int, by delta: CGSize,
                                      in page: CGRect) -> ReaderPDFMark? {
        func moved(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(page.maxX, max(page.minX, point.x + delta.width)),
                    y: min(page.maxY, max(page.minY, point.y + delta.height)))
        }
        var updated = mark
        if var callout = mark.callout?.attached(to: mark.bounds) {
            guard index == 0 || index == 1 else { return nil }
            callout.movePoint(index, to: moved(callout.points[index]))
            updated.callout = callout
            return updated.hasValidGeometry ? updated : nil
        }
        if var shape = mark.vertexShape, shape.points.indices.contains(index) {
            shape.points[index] = moved(shape.points[index])
            updated.vertexShape = shape
            updated.bounds = vertexBounds(shape.points, width: mark.shapeStyle?.width ?? 2)
            return updated.hasValidGeometry ? updated : nil
        }
        guard mark.kind == .arrow, let original = mark.paths?.first, original.count == 2,
              original.indices.contains(index) else { return nil }
        var points = original
        let old = points[index]
        points[index] = CGPoint(x: min(page.maxX, max(page.minX, old.x + delta.width)),
                                y: min(page.maxY, max(page.minY, old.y + delta.height)))
        let fixed = points[1 - index]
        guard hypot(fixed.x - points[index].x, fixed.y - points[index].y) >= 1 else { return nil }
        let left = min(original[0].x, original[1].x) - mark.bounds.minX
        let bottom = min(original[0].y, original[1].y) - mark.bounds.minY
        let right = mark.bounds.maxX - max(original[0].x, original[1].x)
        let top = mark.bounds.maxY - max(original[0].y, original[1].y)
        let x = min(points[0].x, points[1].x) - left
        let y = min(points[0].y, points[1].y) - bottom
        updated.bounds = CGRect(x: x, y: y, width: max(1, max(points[0].x, points[1].x) + right - x),
                                height: max(1, max(points[0].y, points[1].y) + top - y))
        updated.paths = [points]
        return updated.hasValidGeometry ? updated : nil
    }

    static func vertexPath(_ points: [CGPoint], closed: Bool) -> CGPath {
        let path = CGMutablePath()
        if let first = points.first {
            path.move(to: first)
            for point in points.dropFirst() { path.addLine(to: point) }
            if closed { path.closeSubpath() }
        }
        return path
    }

    static func vertexBounds(_ points: [CGPoint], width: CGFloat) -> CGRect {
        vertexPath(points, closed: false).boundingBoxOfPath.insetBy(dx: -width / 2 - 1, dy: -width / 2 - 1)
    }

    static func drawVertexShape(_ shape: ReaderPDFVertexShape, style: ReaderPDFShapeStyle, in context: CGContext) {
        ReaderPDFVertexAnnotation.paint(shape, style: style, in: context)
    }

    static func vertexOutline(_ shape: ReaderPDFVertexShape, style: ReaderPDFShapeStyle) -> CGPath {
        if shape.closed, style.line == .scalloped {
            return ReaderPDFShapeDrawing.cloudPath(shape.points, spacing: max(5, style.width * 2 * (1 + (style.cloud?.intensity ?? 2) / 2)))
        }
        return vertexPath(shape.points, closed: shape.closed)
    }

    private static func hatchingName(_ style: ReaderPDFShapeStyle) -> String? {
        guard style.pattern == .weave, (style.patternRotation ?? 0) == 0 else { return nil }
        return "Earth-0"
    }

    fileprivate static func calloutArrowhead(_ callout: ReaderPDFCallout) -> [CGPath] {
        guard callout.ending != .none else { return [] }
        let tip = callout.tip
        let dx = callout.knee.x - tip.x, dy = callout.knee.y - tip.y
        let length = hypot(dx, dy)
        guard length > 0.01 else { return [] }
        let ux = dx / length, uy = dy / length
        let size = min(length, max(5, callout.width * 3.5))
        let base = CGPoint(x: tip.x + ux * size, y: tip.y + uy * size)
        let half = size * 0.45
        let head = CGMutablePath()
        head.move(to: CGPoint(x: base.x - uy * half, y: base.y + ux * half))
        head.addLine(to: tip)
        head.addLine(to: CGPoint(x: base.x + uy * half, y: base.y - ux * half))
        if callout.ending == .closedArrow { head.closeSubpath() }
        return [head]
    }

    static func drawingBounds(for mark: ReaderPDFMark) -> CGRect {
        if let shape = mark.vertexShape {
            let style = mark.shapeStyle ?? ReaderPDFShapeDrawing.style(for: mark, stroke: nil)
            return vertexOutline(shape, style: style).boundingBoxOfPath.insetBy(dx: -style.width / 2 - 1, dy: -style.width / 2 - 1)
        }
        guard let callout = mark.callout?.attached(to: mark.bounds) else { return mark.bounds }
        let head = calloutArrowhead(callout).reduce(CGRect.null) { $0.union($1.boundingBoxOfPath) }
        return mark.bounds.union(vertexPath(callout.points, closed: false).boundingBoxOfPath).union(head)
            .insetBy(dx: -callout.width / 2 - 1, dy: -callout.width / 2 - 1)
    }

    static func resizedTextBounds(_ bounds: CGRect, on page: CGRect, outwardBy delta: CGFloat,
                                  sideways: Bool, fromMinimum: Bool, minimumWidth: CGFloat = 24) -> CGRect {
        let start = sideways ? bounds.minY : bounds.minX
        let end = sideways ? bounds.maxY : bounds.maxX
        let limit = fromMinimum ? (sideways ? page.minY : page.minX) : (sideways ? page.maxY : page.maxX)
        let available = fromMinimum ? end - limit : limit - start
        let width = min(available, max(min(minimumWidth, available), end - start + delta))
        let origin = fromMinimum ? end - width : start
        if sideways {
            return CGRect(x: bounds.minX, y: origin, width: bounds.width, height: width)
        }
        return CGRect(x: origin, y: bounds.minY, width: width, height: bounds.height)
    }

    static func textResizeAnchor(_ displayed: CGRect, sideways: Bool) -> CGRect {
        guard sideways else { return displayed }
        // Storage uses width in text coordinates and maxY as the top anchor, even for rotated text.
        return CGRect(x: displayed.minX, y: displayed.maxY - displayed.width,
                      width: displayed.height, height: displayed.width)
    }

    static func textPlacement(at point: CGPoint, in page: CGRect) -> CGRect {
        let width = min(160, page.width)
        let height = min(34, page.height)
        return CGRect(x: min(max(page.minX, point.x), page.maxX - width),
                      y: min(max(page.minY, point.y - height), page.maxY - height),
                      width: width, height: height)
    }

    static func pastedText(_ text: String, bookID: String, pageIndex: Int, pageID: String,
                           in visibleBounds: CGRect, style: ReaderPDFTextStyle) throws -> ReaderPDFMark? {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard text.utf8.count <= 32 * 1024 else {
            throw ReaderFailure.storage(String(appLocalized: "Pasted text exceeds the annotation size limit."))
        }
        let anchor = CGPoint(x: visibleBounds.midX - 80, y: visibleBounds.midY)
        let bounds = textPlacement(at: anchor, in: visibleBounds)
        var style = style
        style.rotation = 0
        return ReaderPDFMark(bookID: bookID, pageIndex: pageIndex, pageID: pageID, bounds: bounds,
                             kind: .textBox, contents: text, textStyle: style)
    }

    static func writeSnapshot(_ document: PDFDocument, to url: URL, order: ReaderPDFPageOrder,
                              manifest: [ReaderPDFEmbeddedAnnotation], formSource: URL? = nil,
                              insertedPages: ReaderPDFInsertedPages? = nil) throws {
        try ReaderPDFExportData.writeSnapshot(of: document, to: url, formSource: formSource, insertedPages: insertedPages)
        guard !manifest.isEmpty else { return }
        guard ReaderPDFEmbeddedAnnotation.valid(manifest, on: order),
              let written = PDFDocument(url: url), written.pageCount == document.pageCount
        else { throw ReaderFailure.unsupportedPDFEdit }

        // PDFKit can drop /NM when serializing pages that have been reordered.
        var repairs: [Int: [Int: String]] = [:]
        var repairedAnnotations: [String: PDFAnnotation] = [:]
        for (pageID, entries) in Dictionary(grouping: manifest, by: \.pageID) {
            guard let index = order.indices[pageID], let page = written.page(at: index),
                  let sourcePage = document.page(at: index) else { throw ReaderFailure.unsupportedPDFEdit }
            let actual = page.annotations
            let existingNames = Set(actual.compactMap { $0.value(forAnnotationKey: .name) as? String })
            let missing = entries.filter { !existingNames.contains($0.name) }
            guard !missing.isEmpty else { continue }
            let expected = sourcePage.annotations
            var positions: [String: Int] = [:]
            for (index, annotation) in expected.enumerated() {
                if let name = annotation.value(forAnnotationKey: .name) as? String, positions[name] == nil {
                    positions[name] = index
                }
            }
            for item in missing {
                guard let position = positions[item.name] else { throw ReaderFailure.unsupportedPDFEdit }
                let original = expected[position]
                let matches = actual.indices.filter {
                    repairs[index]?[$0] == nil && actual[$0].value(forAnnotationKey: .name) == nil
                        && sameAnnotation(actual[$0], original)
                }
                let ordinal: Int
                if actual.count == expected.count, matches.contains(position) {
                    ordinal = position
                } else if matches.count == 1, let match = matches.first {
                    ordinal = match
                } else {
                    throw ReaderFailure.unsupportedPDFEdit
                }
                repairs[index, default: [:]][ordinal] = item.name
                repairedAnnotations[item.id] = original
            }
        }
        if !repairs.isEmpty {
            let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
            let repaired = try ReaderPDFExportData.restoringAnnotationNames(in: bytes, names: repairs)
            guard let proof = PDFDocument(data: repaired) else { throw ReaderFailure.unsupportedPDFEdit }
            let checked = detachSnapshot(manifest, from: proof, order: order)
            guard checked.count == manifest.count, repairedAnnotations.allSatisfy({ id, original in
                checked[id].map { sameAnnotation($0, original) } == true
            }) else { throw ReaderFailure.unsupportedPDFEdit }
            try repaired.write(to: url, options: .atomic)
        }
    }

    private static func sameAnnotation(_ first: PDFAnnotation, _ second: PDFAnnotation) -> Bool {
        let a = first.bounds
        let b = second.bounds
        let slash = CharacterSet(charactersIn: "/")
        return first.type?.trimmingCharacters(in: slash) == second.type?.trimmingCharacters(in: slash) && first.contents == second.contents
            && abs(a.minX - b.minX) < 0.002 && abs(a.minY - b.minY) < 0.002
            && abs(a.maxX - b.maxX) < 0.002 && abs(a.maxY - b.maxY) < 0.002
    }

    static func detachSnapshot(_ manifest: [ReaderPDFEmbeddedAnnotation], from document: PDFDocument,
                               order: ReaderPDFPageOrder) -> [String: PDFAnnotation] {
        guard !manifest.isEmpty else { return [:] }
        var detached: [String: PDFAnnotation] = [:]
        for (pageID, entries) in Dictionary(grouping: manifest, by: \.pageID) {
            guard let index = order.indices[pageID], let page = document.page(at: index) else { continue }
            let ids = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.id) })
            var dictionaries: CGPDFArrayRef?
            if let entry = page.pageRef?.dictionary { CGPDFDictionaryGetArray(entry, "Annots", &dictionaries) }
            for (offset, annotation) in page.annotations.enumerated() {
                guard let name = annotation.value(forAnnotationKey: .name) as? String,
                      let id = ids[name], let type = annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                      PDFCatalogSource.snapshotSubtypes.contains(type)
                else { continue }
                // A provisional revision may be displayed before its library marks arrive.
                if type == "FreeText", annotation.value(forAnnotationKey: .defaultAppearance) == nil,
                   let dictionaries {
                    var entry: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(dictionaries, offset, &entry),
                       let appearance = ReaderPDFExportData.legacyFreeTextAppearance(in: entry) {
                        _ = annotation.setValue(appearance, forAnnotationKey: .defaultAppearance)
                    }
                }
                if detached[id] == nil { detached[id] = annotation }
                if let popup = annotation.popup { page.removeAnnotation(popup) }
                page.removeAnnotation(annotation)
            }
        }
        return detached
    }

    static func committedRepresentation(of document: PDFDocument, order: ReaderPDFPageOrder, provisional: [ReaderPDFEmbeddedAnnotation],
                                        replacingWith marks: [ReaderPDFMark], options: [PDFDocumentWriteOption: Any] = [:],
                                        formSource: URL? = nil, originalNotes: ReaderPDFOriginalNotes? = nil,
                                        authoredStamps: [String: AuthoredStamp] = [:],
                                        reviews: [Int: [String: Review]] = [:]) throws -> Data {
        guard !provisional.isEmpty else {
            return try ReaderPDFExportData.representation(of: document, options: options, formSource: formSource,
                                                          originalNotes: originalNotes, reviews: reviews)
        }
        // PDFKit can retain removed annotations in the view's accessibility tree.
        let workspace = try ReaderBackupWorkspace()
        let source = workspace.directory.appending(path: "Source.pdf")
        try writeSnapshot(document, to: source, order: order, manifest: provisional, formSource: formSource)
        guard let copy = PDFDocument(url: source), copy.pageCount == document.pageCount,
              detachSnapshot(provisional, from: copy, order: order).count == provisional.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        for mark in marks {
            guard let index = order.index(for: mark),
                  let page = copy.page(at: index),
                  let annotation = self.annotation(for: mark, on: page, authoredStamp: authoredStamps[mark.id]) else { continue }
            page.addAnnotation(annotation)
        }
        return try ReaderPDFExportData.representation(of: copy, options: options, formSource: source,
                                                      originalNotes: originalNotes, reviews: reviews)
    }

    static func originals(on page: PDFPage, index: Int, scope: ReaderBookGeneration,
                          includesDrawingAnnotations: Bool = true, recoversInkOutsideBounds: Bool = true)
        -> [(annotation: PDFAnnotation, mark: ReaderPDFMark)] {
        let annotations = page.annotations
        let identities = originalIdentities(for: annotations, pageIndex: index)
        let pageID = ReaderPDFAnchor.originalID(at: index)
        var dictionaries: CGPDFArrayRef?
        if let page = page.pageRef?.dictionary {
            CGPDFDictionaryGetArray(page, "Annots", &dictionaries)
        }
        let replies = reviewReplies(on: page)
        return annotations.enumerated().compactMap { offset, annotation in
            guard replies.parents[offset] == nil else { return nil }
            var dictionary: CGPDFDictionaryRef?
            if let dictionaries { CGPDFArrayGetDictionary(dictionaries, offset, &dictionary) }
            guard var mark = originalMark(annotation, pageID: pageID, index: index,
                                          origin: identities[offset], scope: scope, legacyInk: !includesDrawingAnnotations,
                                          dictionary: dictionary, recoversInkOutsideBounds: recoversInkOutsideBounds) else { return nil }
            if let review = replies.states[offset] {
                mark.completed = review.completed
                mark.reviewer = review.author
                mark.reviewedAt = review.date
            }
            return (annotation, mark)
        }
    }

    private static func originalIdentities(for annotations: [PDFAnnotation], pageIndex: Int) -> [String] {
        let pageID = ReaderPDFAnchor.originalID(at: pageIndex)
        let names = annotations.map { $0.value(forAnnotationKey: .name) as? String }
        let counts = Dictionary(names.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        return names.enumerated().map { index, name in
            let identity = if let name, !name.isEmpty, counts[name] == 1 { "name:\(name)" } else { "index:\(index)" }
            return ReaderPDFMark.originalIdentity(pageID: pageID, annotation: identity)
        }
    }

    typealias Review = PDFCatalogAnnotation.Review

    static func reviewsForExport(_ marks: [ReaderPDFMark], order: ReaderPDFPageOrder, defaults: [String: Review]) -> [Int: [String: Review]] {
        var result: [Int: [String: Review]] = [:]
        for mark in marks {
            guard let index = order.index(for: mark) else { continue }
            let original = defaults[mark.id]
            guard let completed = mark.completed ?? original?.completed else { continue }
            let matchingOriginal = original?.completed == completed ? original : nil
            result[index, default: [:]][mark.id] = Review(completed: completed,
                author: mark.reviewer ?? matchingOriginal?.author, date: mark.reviewedAt ?? matchingOriginal?.date)
        }
        return result
    }

    static func reviewReplies(on page: PDFPage) -> (parents: [Int: Int], states: [Int: Review]) {
        guard let dictionary = page.pageRef?.dictionary else { return ([:], [:]) }
        return PDFCatalogAnnotation.reviewReplies(in: dictionary)
    }

    private static func pdfDate(_ key: String, in entry: CGPDFDictionaryRef?) -> Date? {
        var value: CGPDFStringRef?
        guard let entry, CGPDFDictionaryGetString(entry, key, &value), let value else { return nil }
        return CGPDFStringCopyDate(value) as Date?
    }

    struct AuthoredStamp {
        let annotation: PDFAnnotation
        let document: PDFDocument
    }

    static func originalReviewMetadata(in document: PDFDocument, scope: ReaderBookGeneration)
        -> (states: [String: Review], replies: Set<String>) {
        var states: [String: Review] = [:]
        var replies = Set<String>()
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let review = reviewReplies(on: page)
            guard !review.parents.isEmpty else { continue }
            let identities = originalIdentities(for: page.annotations, pageIndex: index)
            for (offset, state) in review.states where identities.indices.contains(offset) {
                states[ReaderPDFMark.nativeID(identities[offset], for: scope)] = state
            }
            for offset in review.parents.keys where identities.indices.contains(offset) {
                replies.insert(ReaderPDFMark.nativeID(identities[offset], for: scope))
            }
        }
        return (states, replies)
    }

    static func originalStamps(in document: PDFDocument, scope: ReaderBookGeneration) -> [String: AuthoredStamp] {
        var result: [String: AuthoredStamp] = [:]
        let stampPages = (0..<document.pageCount).filter { index in
            guard let page = document.page(at: index)?.pageRef?.dictionary else { return false }
            var annotations: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(page, "Annots", &annotations), let annotations else { return false }
            return (0..<CGPDFArrayGetCount(annotations)).contains { index in
                var entry: CGPDFDictionaryRef?
                var subtype: UnsafePointer<CChar>?
                return CGPDFArrayGetDictionary(annotations, index, &entry) && entry.map {
                    CGPDFDictionaryGetName($0, "Subtype", &subtype) && subtype.map { String(cString: $0) == "Stamp" } == true
                } == true
            }
        }
        for index in stampPages {
            guard let page = document.page(at: index) else { continue }
            for (annotation, mark) in originals(on: page, index: index, scope: scope) where mark.kind == .stamp {
                result[mark.id] = AuthoredStamp(annotation: annotation, document: document)
            }
        }
        return result
    }

    @discardableResult
    static func removeOriginals(from document: PDFDocument, pages: [String], scope: ReaderBookGeneration,
                                original: PDFDocument? = nil, includesDrawingAnnotations: Bool = true, drawingsOnly: Bool = false,
                                recoversInkOutsideBounds: Bool = true, includesShapeGeometry: Bool = true,
                                onOriginalFont: ((String, String) -> Void)? = nil) -> Bool {
        var changed = false
        for (index, pageID) in pages.enumerated() {
            guard let originalIndex = ReaderPDFAnchor.originalIndex(of: pageID),
                  let page = document.page(at: index) else { continue }
            let candidates = originals(on: page, index: originalIndex, scope: scope,
                                       includesDrawingAnnotations: includesDrawingAnnotations,
                                       recoversInkOutsideBounds: recoversInkOutsideBounds)
                .filter {
                    let geometry = $0.mark.callout != nil || $0.mark.vertexShape != nil || $0.mark.shapeStyle?.cloud != nil
                    if geometry { return includesShapeGeometry }
                    return !drawingsOnly || $0.mark.kind == .stamp || $0.mark.kind == .ink
                }
            guard !candidates.isEmpty else { continue }
            let reference = original?.page(at: originalIndex).map {
                Dictionary(uniqueKeysWithValues: originals(on: $0, index: originalIndex, scope: scope,
                                                          includesDrawingAnnotations: includesDrawingAnnotations,
                                                          recoversInkOutsideBounds: recoversInkOutsideBounds)
                    .map { ($0.mark.id, $0.mark) })
            }
            let originalAnnotations = page.annotations
            let replies = reviewReplies(on: page).parents
            var removed = Set<Int>()
            for (annotation, mark) in candidates {
                if original != nil {
                    let bounds = mark.bounds
                    // PDFKit can round-trip decimal Rect edges with slightly different precision.
                    guard let existing = reference?[mark.id], existing.kind == mark.kind,
                          existing.contents == mark.contents,
                          abs(existing.bounds.minX - bounds.minX) <= 0.002,
                          abs(existing.bounds.minY - bounds.minY) <= 0.002,
                          abs(existing.bounds.maxX - bounds.maxX) <= 0.002,
                          abs(existing.bounds.maxY - bounds.maxY) <= 0.002 else { continue }
                }
                if mark.kind == .textBox, let name = mark.nativeStyle?.fontName, name != annotation.font?.fontName {
                    onOriginalFont?(mark.id, name)
                }
                if let popup = annotation.popup { page.removeAnnotation(popup) }
                if let offset = originalAnnotations.firstIndex(where: { $0 === annotation }) { removed.insert(offset) }
                page.removeAnnotation(annotation)
                changed = true
            }
            if !removed.isEmpty {
                for (index, parent) in replies where removed.contains(parent) && originalAnnotations.indices.contains(index) {
                    let reply = originalAnnotations[index]
                    if let popup = reply.popup { page.removeAnnotation(popup) }
                    page.removeAnnotation(reply)
                }
            }
        }
        return changed
    }

    // PDFKit may report Helvetica when /DA names an embedded resource such
    // as /C1. /DS can supply its actual installed PostScript or family name.
    private static func originalTextFont(_ annotation: PDFAnnotation) -> AnnotationFont? {
        styledFont(annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/DS")) as? String,
                   fallback: annotation.font)
    }

    private static func styledFont(_ style: String?, fallback: AnnotationFont?) -> AnnotationFont? {
        guard let style, style.utf8.count <= 8192 else { return fallback }
        for property in style.split(separator: ";") {
            let pair = property.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "font-family" else { continue }
            let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))
            for family in pair[1].split(separator: ",") {
                let name = family.trimmingCharacters(in: trim)
                guard !name.isEmpty, name.utf8.count <= 128 else { continue }
                if let font = AnnotationFont(name: name, size: fallback?.pointSize ?? 12) { return font }
            }
        }
        return fallback
    }

    /// Import from the immutable PDF, before any view creates or mutates annotations.
    static func importedMark(_ record: PDFCatalogAnnotation, in dictionary: CGPDFDictionaryRef,
                             index: Int, scope: ReaderBookGeneration) -> ReaderPDFMark? {
        guard let kind = originalKind(record.subtype, legacyInk: false) else { return nil }
        let pageID = ReaderPDFAnchor.originalID(at: index)
        let origin = ReaderPDFMark.originalIdentity(pageID: pageID, annotation: record.identity)
        let bounds = record.bounds
        var mark = ReaderPDFMark(id: ReaderPDFMark.nativeID(origin, for: scope), bookID: scope.bookID,
            pageIndex: index, pageID: pageID, bounds: bounds, kind: kind, contents: record.contents,
            createdAt: record.created ?? record.modified ?? Date(timeIntervalSince1970: 0),
            libraryGeneration: scope.number == 0 ? nil : scope.number, nativeOriginID: origin,
            completed: record.review?.completed, modifiedAt: record.modified,
            reviewer: record.review?.author, reviewedAt: record.review?.date)
        var style = ReaderPDFAnnotationStyle(color: pdfColor("C", in: dictionary),
            interiorColor: pdfColor("IC", in: dictionary), author: record.author,
            displayed: record.flags & 0x22 == 0, printed: record.flags & 4 != 0)
        if hasPDFArray("C", in: dictionary), style.color == nil {
            style.color = .init(red: 0, green: 0, blue: 0, alpha: 0)
        } else if let color = style.color, let alpha = pdfNumber("CA", in: dictionary) {
            style.color = .init(red: color.red, green: color.green, blue: color.blue, alpha: min(1, max(0, alpha)))
        }
        var border: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dictionary, "BS", &border), let border {
            style.lineWidth = pdfNumber("W", in: border) ?? 1
            style.borderStyle = ["S", "D", "B", "I", "U"].firstIndex(of: pdfName("S", in: border) ?? "S") ?? 0
            if hasPDFArray("D", in: border) { style.dashPattern = pdfNumbers("D", in: border) }
        } else {
            var legacy: CGPDFArrayRef?
            var width: CGFloat = 0
            if CGPDFDictionaryGetArray(dictionary, "Border", &legacy), let legacy, CGPDFArrayGetCount(legacy) >= 3,
               CGPDFArrayGetNumber(legacy, 2, &width) {
                style.lineWidth = width
                style.borderStyle = 0
                var pattern: CGPDFArrayRef?
                if CGPDFArrayGetCount(legacy) > 3, CGPDFArrayGetArray(legacy, 3, &pattern), let pattern,
                   (1...32).contains(CGPDFArrayGetCount(pattern)) {
                    var dash = [CGFloat](repeating: 0, count: CGPDFArrayGetCount(pattern))
                    for i in dash.indices where !CGPDFArrayGetNumber(pattern, i, &dash[i]) { return nil }
                    style.dashPattern = dash
                    style.borderStyle = 1
                }
            }
        }
        func string(_ key: String) -> String? {
            var raw: CGPDFStringRef?
            guard CGPDFDictionaryGetString(dictionary, key, &raw), let raw,
                  CGPDFStringGetLength(raw) <= 16384 else { return nil }
            return CGPDFStringCopyTextString(raw) as String?
        }
        switch kind {
        case .highlight, .underline, .strikeOut, .squiggly:
            if hasPDFArray("QuadPoints", in: dictionary) { mark.quadrilateralPoints = pdfPoints("QuadPoints", in: dictionary) }
        case .note:
            let icons = ["Comment", "Key", "Note", "Help", "NewParagraph", "Paragraph", "Insert"]
            style.noteIcon = icons.firstIndex(of: pdfName("Name", in: dictionary) ?? "Note") ?? 2
        case .ink:
            mark.paths = nativeInkPaths(nil, in: bounds, dictionary: dictionary).flatMap {
                normalizedInkPaths($0, in: bounds, lineWidth: style.lineWidth ?? 1, recoversOutsideBounds: true)
            }
        case .arrow:
            mark.paths = [pdfPoints("L", in: dictionary)]
            var ends: CGPDFArrayRef?
            func ending(_ index: Int) -> Int {
                var value: UnsafePointer<CChar>?
                guard let ends, CGPDFArrayGetCount(ends) > index, CGPDFArrayGetName(ends, index, &value),
                      let value else { return 0 }
                let names = ["None", "Square", "Circle", "Diamond", "OpenArrow", "ClosedArrow"]
                return names.firstIndex(of: String(cString: value)) ?? 0
            }
            CGPDFDictionaryGetArray(dictionary, "LE", &ends)
            style.startLine = ending(0)
            style.endLine = ending(1)
        case .stamp:
            setStamp(&mark, name: pdfName("Name", in: dictionary) ?? "Draft",
                     authoredText: string("ReaddleStampText"), signature: pdfNumber("ReaddleSignType", in: dictionary) == 1,
                     color: style.color)
        case .textBox:
            let appearance = string("DA") ?? ReaderPDFExportData.legacyFreeTextAppearance(in: dictionary) ?? ""
            readTextStyle(appearance, css: string("DS"), into: &style)
            let alignment = pdfNumber("Q", in: dictionary)
            style.alignment = (alignment == 1 ? NSTextAlignment.center : alignment == 2 ? .right : .left).rawValue
        default: break
        }
        mark.nativeStyle = style
        return finishGeometry(mark, subtype: record.subtype, dictionary: dictionary)
    }

    /// Treat DA as data. Recognize font and fill operands only.
    private static func readTextStyle(_ appearance: String, css: String?, into style: inout ReaderPDFAnnotationStyle) {
        let words = appearance.split(whereSeparator: \.isWhitespace)
        var font = "Helvetica"
        var size: CGFloat = 12
        for i in words.indices {
            if words[i] == "Tf", i >= 2, words[i - 2].hasPrefix("/"), let n = Double(words[i - 1]) {
                if (1...300).contains(n) { size = CGFloat(n) }
                font = String(words[i - 2].dropFirst())
            }
            let count = ["g": 1, "rg": 3, "k": 4][String(words[i])] ?? 0
            guard count > 0, i >= count else { continue }
            let numbers = words[(i-count)..<i].compactMap { Double($0).map { CGFloat($0) } }
            if numbers.count == count { style.fontColor = pdfColor(numbers) }
        }
        let aliases = ["Helv": "Helvetica", "TiRo": "Times-Roman", "Cour": "Courier"]
        let fallback = AnnotationFont(name: aliases[font] ?? font, size: size) ?? AnnotationFont(name: "Helvetica", size: size)
        style.fontName = styledFont(css, fallback: fallback)?.fontName
        style.fontSize = size
    }

    private static func originalMark(_ annotation: PDFAnnotation, pageID: String, index: Int,
                                     origin: String, scope: ReaderBookGeneration, legacyInk: Bool,
                                     dictionary: CGPDFDictionaryRef?, recoversInkOutsideBounds: Bool) -> ReaderPDFMark? {
        // PDF annotation flags ReadOnly, Locked and LockedContents.
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        guard flags & 0x2C0 == 0, annotation.action == nil else { return nil }
        // Keep action-bearing originals on the page when replacing adopted marks.
        if let dictionary, CGPDFDictionaryGetObject(dictionary, "AA", nil)
            || CGPDFDictionaryGetObject(dictionary, "A", nil) { return nil }
        let subtype = pdfName("Subtype", in: dictionary) ?? annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let kind = originalKind(subtype, legacyInk: legacyInk) else { return nil }
        let bounds = annotation.bounds
        let contents = annotation.contents ?? ""
        guard contents.utf8.count <= 32 * 1024 else { return nil }
        let creation = pdfDate("CreationDate", in: dictionary)
        var mark = ReaderPDFMark(id: ReaderPDFMark.nativeID(origin, for: scope), bookID: scope.bookID,
                                 pageIndex: index, pageID: pageID, bounds: bounds, kind: kind, contents: contents,
                                 createdAt: creation ?? annotation.modificationDate ?? Date(timeIntervalSince1970: 0),
                                 libraryGeneration: scope.number == 0 ? nil : scope.number, nativeOriginID: origin,
                                 modifiedAt: annotation.modificationDate)
        switch kind {
        case .highlight, .underline, .strikeOut, .squiggly:
            mark.quadrilateralPoints = annotation.quadrilateralPoints?.map { pagePoint(point(from: $0), in: bounds) }
        case .ink:
            if legacyInk {
                guard let strokes = annotation.paths, !strokes.isEmpty, strokes.count <= 64 else { return nil }
                var points: [[CGPoint]] = []
                for stroke in strokes {
                    guard let path = inkPoints(stroke, in: bounds) else { return nil }
                    points.append(path)
                }
                mark.paths = points
            } else {
                mark.paths = nativeInkPaths(annotation, in: bounds, dictionary: dictionary).flatMap {
                    normalizedInkPaths($0, in: bounds, lineWidth: annotation.border?.lineWidth ?? 1,
                                       recoversOutsideBounds: recoversInkOutsideBounds)
                }
            }
        case .arrow:
            mark.paths = [[pagePoint(annotation.startPoint, in: bounds), pagePoint(annotation.endPoint, in: bounds)]]
        case .stamp:
            let name = annotation.stampName?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "Draft"
            let authoredText = annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/ReaddleStampText")) as? String
            let signType = annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/ReaddleSignType")) as? NSNumber
            let signature = signType?.intValue == 1
            setStamp(&mark, name: name, authoredText: authoredText, signature: signature,
                     color: components(annotation.color))
        default:
            break
        }
        let textBox = kind == .textBox
        // Let PDFKit interpret the recovered operators on a temporary object.
        // The source annotation and its appearance stream must stay untouched.
        let textSource: PDFAnnotation
        if textBox, annotation.value(forAnnotationKey: .defaultAppearance) == nil,
           let appearance = ReaderPDFExportData.legacyFreeTextAppearance(in: dictionary) {
            textSource = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: [PDFAnnotationKey.defaultAppearance: appearance])
        } else {
            textSource = annotation
        }
        let originalFont = textBox ? originalTextFont(textSource) : nil
        let border = annotation.border
        mark.nativeStyle = ReaderPDFAnnotationStyle(
            color: components(annotation.color), interiorColor: annotation.interiorColor.flatMap(components),
            fontColor: textBox ? textSource.fontColor.flatMap(components) : nil,
            fontName: originalFont?.fontName, fontSize: originalFont?.pointSize,
            alignment: textBox ? annotation.alignment.rawValue : nil, author: annotation.userName,
            displayed: annotation.shouldDisplay, printed: annotation.shouldPrint,
            noteIcon: kind == .note ? annotation.iconType.rawValue : nil,
            startLine: kind == .arrow ? annotation.startLineStyle.rawValue : nil,
            endLine: kind == .arrow ? annotation.endLineStyle.rawValue : nil,
            lineWidth: border?.lineWidth, borderStyle: border?.style.rawValue,
            dashPattern: (border?.dashPattern as? [NSNumber])?.map { CGFloat($0.doubleValue) })
        return finishGeometry(mark, subtype: subtype, dictionary: dictionary)
    }

    private static func setStamp(_ mark: inout ReaderPDFMark, name: String, authoredText: String?,
                                 signature: Bool, color: ReaderPDFAnnotationStyle.Color?) {
        let standardName = name.hasPrefix("SB") ? String(name.dropFirst(2)) : name
        let standard = ReaderPDFStamp.Standard(rawValue: standardName) ?? (name == "SHAccepted" ? .check : nil)
        let candidate = authoredText ?? standard?.label ?? (mark.contents.isEmpty ? name : mark.contents)
        let cleaned = String(String.UnicodeScalarView(candidate.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }.prefix(64))).trimmingCharacters(in: .whitespacesAndNewlines)
        let title = cleaned.isEmpty ? (signature ? String(appLocalized: "Handwritten Signature") : String(appLocalized: "Stamp")) : cleaned
        let color = color.flatMap { $0.alpha > 0 ? $0 : nil }
            ?? standard?.color ?? ReaderPDFStamp.Standard.draft.color
        mark.contents = title
        mark.stamp = ReaderPDFStamp(text: title, standard: standard, color: color)
        mark.nativeStampName = name.isEmpty || name.utf8.count > 128 ? "Draft" : name
        mark.nativeStampSignature = signature ? true : nil
    }

    private static func originalKind(_ subtype: String?, legacyInk: Bool) -> ReaderPDFMark.Kind? {
        let kind: ReaderPDFMark.Kind
        switch subtype {
        case "Highlight": kind = .highlight
        case "Underline": kind = .underline
        case "Squiggly": kind = .squiggly
        case "StrikeOut": kind = .strikeOut
        case "Text": kind = .note
        case "Ink": kind = .ink
        case "Square", "PolyLine", "Polygon": kind = .rectangle
        case "Circle": kind = .ellipse
        case "Line": kind = .arrow
        case "FreeText": kind = .textBox
        case "Stamp" where !legacyInk: kind = .stamp
        default: return nil
        }
        return kind
    }

    private static func finishGeometry(_ source: ReaderPDFMark, subtype: String?,
                                       dictionary: CGPDFDictionaryRef?) -> ReaderPDFMark? {
        var mark = source
        let kind = mark.kind
        let bounds = mark.bounds
        let stroke = mark.nativeStyle?.color.flatMap { $0.alpha > 0 ? $0 : nil }
        if kind == .textBox, Self.pdfName("IT", in: dictionary) == "FreeTextCallout" {
            let points = Self.pdfPoints("CL", in: dictionary)
            if points.count == 2 || points.count == 3, let first = points.first, let last = points.last {
                let knee = points.count == 3 ? points[1] : CGPoint(x: (first.x + last.x) / 2, y: (first.y + last.y) / 2)
                mark.callout = .init(tip: first, knee: knee, attachment: last,
                                     width: min(24, mark.nativeStyle?.lineWidth ?? 1),
                                     ending: Self.pdfName("LE", in: dictionary).flatMap(ReaderPDFCallout.Ending.init(rawValue:)) ?? .none)
                let borderColor = Self.pdfNumbers("SynomancerBorderColor", in: dictionary)
                if borderColor.count == 4 {
                    mark.callout?.borderColor = .init(red: borderColor[0], green: borderColor[1], blue: borderColor[2], alpha: borderColor[3])
                }
                let line = ReaderPDFShapeDrawing.style(for: mark, stroke: stroke).line
                mark.callout?.borderLine = line
                if let inner = Self.insetRectangle(bounds, insets: Self.pdfNumbers("RD", in: dictionary)) { mark.bounds = inner }
                mark.callout = mark.callout?.attached(to: mark.bounds)
                mark.textStyle = .init(fontName: mark.nativeStyle?.fontName,
                                       size: min(144, max(4, mark.nativeStyle?.fontSize ?? 12)),
                                       foreground: mark.nativeStyle?.fontColor, background: Self.pdfColor("C", in: dictionary))
            }
        } else if subtype == "PolyLine" || subtype == "Polygon" {
            var freeform = CGPDFBoolean(0)
            if let dictionary { _ = CGPDFDictionaryGetBoolean(dictionary, "SynomancerFreeformCloud", &freeform) }
            let geometry = ReaderPDFVertexShape(points: Self.pdfPoints("Vertices", in: dictionary), closed: subtype == "Polygon",
                                                isFreeformCloud: freeform != 0 ? true : nil)
            guard geometry.isValid else { return nil }
            mark.vertexShape = geometry
            var style = ReaderPDFShapeDrawing.style(for: mark, stroke: stroke ?? components(.black))
            if let dictionary, Self.hasPDFArray("C", in: dictionary) { style.stroke = Self.pdfColor("C", in: dictionary) }
            if let dictionary, Self.hasPDFArray("IC", in: dictionary) { style.fill = Self.pdfColor("IC", in: dictionary) }
            if let opacity = Self.pdfNumber("CA", in: dictionary) { style.opacity = min(1, max(0, opacity)) }
            if geometry.closed {
                style.cloud = Self.pdfCloud(in: dictionary, bounds: bounds)
                if style.cloud != nil { style.line = .scalloped }
                Self.readHatch(in: dictionary, into: &style)
            }
            mark.shapeStyle = style
        } else if kind == .rectangle || kind == .ellipse, let dictionary {
            if let cloud = Self.pdfCloud(in: dictionary, bounds: bounds) {
                var style = ReaderPDFShapeDrawing.style(for: mark, stroke: stroke ?? components(.black))
                style.line = .scalloped
                style.cloud = cloud
                if Self.hasPDFArray("C", in: dictionary) { style.stroke = Self.pdfColor("C", in: dictionary) }
                if Self.hasPDFArray("IC", in: dictionary) { style.fill = Self.pdfColor("IC", in: dictionary) }
                if let opacity = Self.pdfNumber("CA", in: dictionary) { style.opacity = min(1, max(0, opacity)) }
                Self.readHatch(in: dictionary, into: &style)
                mark.shapeStyle = style
            }
        }
        return mark.hasValidGeometry ? mark : nil
    }

    private static func readHatch(in dictionary: CGPDFDictionaryRef?, into style: inout ReaderPDFShapeStyle) {
        let name = pdfName("ReaddleHatchingType", in: dictionary)
        if let pattern = pdfName("SynomancerHatch", in: dictionary).flatMap(ReaderPDFShapeStyle.Pattern.init(rawValue:)) {
            style.pattern = pattern
        } else if name?.hasPrefix("Earth-") == true { style.pattern = .weave }
        let angle = pdfNumber("SynomancerHatchRotation", in: dictionary)
            ?? name?.split(separator: "-").last.flatMap { Double($0) }.map { CGFloat($0) }
        if let angle, [0, 45, 90, 135].contains(angle) { style.patternRotation = Int(angle) }
    }

    private static func hasPDFArray(_ key: String, in dictionary: CGPDFDictionaryRef) -> Bool {
        var array: CGPDFArrayRef?
        return CGPDFDictionaryGetArray(dictionary, key, &array)
    }

    private static func pdfColor(_ key: String, in dictionary: CGPDFDictionaryRef?) -> ReaderPDFAnnotationStyle.Color? {
        pdfColor(pdfNumbers(key, in: dictionary))
    }

    private static func pdfColor(_ values: [CGFloat]) -> ReaderPDFAnnotationStyle.Color? {
        guard values.allSatisfy({ (0...1).contains($0) }) else { return nil }
        switch values.count {
        case 3: return .init(red: values[0], green: values[1], blue: values[2], alpha: 1)
        case 1: return .init(red: values[0], green: values[0], blue: values[0], alpha: 1)
        case 4:
            return .init(red: (1 - values[0]) * (1 - values[3]), green: (1 - values[1]) * (1 - values[3]),
                         blue: (1 - values[2]) * (1 - values[3]), alpha: 1)
        default: return nil
        }
    }

    private static func pdfName(_ key: String, in dictionary: CGPDFDictionaryRef?) -> String? {
        var name: UnsafePointer<CChar>?
        guard let dictionary, CGPDFDictionaryGetName(dictionary, key, &name), let name else { return nil }
        return String(cString: name)
    }

    private static func pdfNumber(_ key: String, in dictionary: CGPDFDictionaryRef?) -> CGFloat? {
        var number: CGPDFReal = 0
        guard let dictionary, CGPDFDictionaryGetNumber(dictionary, key, &number), number.isFinite else { return nil }
        return number
    }

    private static func pdfCloud(in dictionary: CGPDFDictionaryRef?, bounds: CGRect) -> ReaderPDFCloudBorder? {
        var effect: CGPDFDictionaryRef?
        guard let dictionary, CGPDFDictionaryGetDictionary(dictionary, "BE", &effect), pdfName("S", in: effect) == "C" else { return nil }
        let insets = pdfNumbers("RD", in: dictionary)
        return .init(intensity: min(2, max(0, pdfNumber("I", in: effect) ?? 0)),
                     insets: insetRectangle(bounds, insets: insets) == nil ? nil : insets)
    }

    private static func pdfNumbers(_ key: String, in dictionary: CGPDFDictionaryRef?) -> [CGFloat] {
        var array: CGPDFArrayRef?
        guard let dictionary, CGPDFDictionaryGetArray(dictionary, key, &array), let array else { return [] }
        let count = CGPDFArrayGetCount(array)
        guard count <= ReaderPDFMark.maximumPathPoints * 2 else { return [] }
        var result: [CGFloat] = []
        for index in 0..<count {
            var number: CGPDFReal = 0
            guard CGPDFArrayGetNumber(array, index, &number), number.isFinite else { return [] }
            result.append(number)
        }
        return result
    }

    private static func pdfPoints(_ key: String, in dictionary: CGPDFDictionaryRef?) -> [CGPoint] {
        let coordinates = pdfNumbers(key, in: dictionary)
        guard coordinates.count.isMultiple(of: 2) else { return [] }
        return stride(from: 0, to: coordinates.count, by: 2).map { CGPoint(x: coordinates[$0], y: coordinates[$0 + 1]) }
    }

    private static func insetRectangle(_ bounds: CGRect, insets: [CGFloat]) -> CGRect? {
        guard insets.count == 4, insets.allSatisfy({ $0 >= 0 }),
              bounds.width > insets[0] + insets[2], bounds.height > insets[1] + insets[3] else { return nil }
        return CGRect(x: bounds.minX + insets[0], y: bounds.minY + insets[1],
                      width: bounds.width - insets[0] - insets[2], height: bounds.height - insets[1] - insets[3])
    }

    /// File edits can translate an existing annotation and change its comment.
    /// Keep the library's richer appearance and stable page identity.
    static func fileRevision(of mark: ReaderPDFMark, record: PDFCatalogAnnotation) -> ReaderPDFMark? {
        let bounds = drawingBounds(for: mark)
        guard abs(bounds.width - record.bounds.width) < 0.01,
              abs(bounds.height - record.bounds.height) < 0.01 else { return nil }
        let dx = record.bounds.minX - bounds.minX, dy = record.bounds.minY - bounds.minY
        var result = mark
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            let moved = mark.bounds.offsetBy(dx: dx, dy: dy)
            if mark.hasDrawingHandles {
                guard let drawing = transformingDrawing(mark, to: moved) else { return nil }
                result = drawing
            } else {
                result.bounds = moved
                result.quadrilateralPoints = mark.quadrilateralPoints?.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            }
        }
        result.contents = record.contents
        if result != mark { result.modifiedAt = Date() }
        return result.hasValidGeometry ? result : nil
    }

    static func newFileMark(_ record: PDFCatalogAnnotation, in dictionary: CGPDFDictionaryRef,
                            pageID: String, index: Int, scope: ReaderBookGeneration) -> ReaderPDFMark? {
        var generated = CGPDFBoolean(0)
        guard let id = record.name, UUID(uuidString: id)?.uuidString == id,
              record.identity == "name:" + id, record.subtype != "Stamp",
              CGPDFDictionaryGetBoolean(dictionary, "SynomancerFileMark", &generated), generated != 0,
              !CGPDFDictionaryGetObject(dictionary, "IRT", nil),
              let imported = importedMark(record, in: dictionary, index: index, scope: scope),
              let style = imported.nativeStyle else { return nil }
        var mark = ReaderPDFMark(id: id, bookID: scope.bookID, pageIndex: index, pageID: pageID,
            bounds: imported.bounds, kind: imported.kind, contents: record.contents, paths: imported.paths,
            libraryGeneration: scope.number == 0 ? nil : scope.number, quadrilateralPoints: imported.quadrilateralPoints,
            vertexShape: imported.vertexShape, author: record.author)
        switch mark.kind {
        case .note:
            mark.noteStyle = .init(color: style.color)
        case .highlight, .underline, .strikeOut, .squiggly:
            mark.markupColor = style.color
        case .ink:
            mark.penStyle = .init(width: style.lineWidth ?? 2, color: style.color)
        case .rectangle, .ellipse, .arrow:
            let ends: ReaderPDFShapeStyle.Ends = style.endLine == 0 ? .none : .arrow
            mark.shapeStyle = imported.shapeStyle ?? .init(width: style.lineWidth ?? 2, ends: ends,
                                                           stroke: style.color, fill: style.interiorColor)
        case .textBox:
            mark.textStyle = imported.textStyle ?? .init(fontName: style.fontName, size: style.fontSize ?? 12,
                                                          foreground: style.fontColor)
            mark.callout = imported.callout
        case .stamp, .signature: return nil
        }
        return mark.hasValidGeometry ? mark : nil
    }

    /// Reuse the original appearance only when all visual properties match.
    static func nativeSnapshot(from old: ReaderPDFMark, to mark: ReaderPDFMark, record: PDFCatalogAnnotation,
                               page: Int) -> PDFNativeSnapshot? {
        guard old.kind == mark.kind, old.bounds.size == mark.bounds.size, mark.hasValidGeometry else { return nil }
        let delta = CGSize(width: mark.bounds.minX - old.bounds.minX, height: mark.bounds.minY - old.bounds.minY)
        var candidate = old
        if delta != .zero {
            if old.hasDrawingHandles {
                guard let moved = transformingDrawing(old, to: mark.bounds) else { return nil }
                candidate = moved
            } else {
                candidate.bounds = mark.bounds
                candidate.quadrilateralPoints = old.quadrilateralPoints?.map {
                    CGPoint(x: $0.x + delta.width, y: $0.y + delta.height)
                }
            }
        }
        candidate.contents = mark.contents
        candidate.createdAt = mark.createdAt
        candidate.modifiedAt = mark.modifiedAt
        candidate.author = mark.author
        candidate.completed = mark.completed
        candidate.reviewer = mark.reviewer
        candidate.reviewedAt = mark.reviewedAt
        guard candidate == mark else { return nil }
        return .init(page: page, original: record, identifier: mark.id, delta: delta,
                     comment: old.contents == mark.contents ? nil : mark.contents,
                     author: mark.author, modified: mark.modifiedAt)
    }

    /// Preserve the source appearance of an authored stamp when only its frame changes.
    /// Other edited drawings need a new appearance at the original object reference.
    static func redrawSnapshot(from old: ReaderPDFMark, to mark: ReaderPDFMark, record: PDFCatalogAnnotation,
                               page: Int) throws -> PDFNativeSnapshot? {
        guard old.kind == mark.kind, mark.hasValidGeometry else { return nil }
        if mark.kind == .stamp, old.stamp == mark.stamp, old.nativeStampName == mark.nativeStampName,
           old.nativeStampSignature == mark.nativeStampSignature {
            return .init(page: page, original: record, identifier: mark.id,
                         comment: old.contents == mark.contents ? nil : mark.contents,
                         author: mark.author, modified: mark.modifiedAt, stampBounds: mark.bounds)
        }
        guard let snapshot = try rebuiltSnapshot(mark, page: page) else { return nil }
        return .init(original: record, redrawing: snapshot)
    }

    static func rebuiltSnapshot(_ source: ReaderPDFMark, page: Int) throws -> PDFSnapshotAnnotation? {
        var mark = source
        if let style = mark.nativeStyle {
            switch mark.kind {
            case .ink:
                if mark.penStyle == nil { mark.penStyle = .init(width: style.lineWidth ?? 1, color: style.color) }
            case .rectangle, .ellipse, .arrow:
                if mark.shapeStyle == nil {
                    mark.shapeStyle = ReaderPDFShapeDrawing.style(for: mark, stroke: style.color ?? components(.black))
                }
            case .textBox:
                if mark.textStyle == nil {
                    mark.textStyle = .init(fontName: style.fontName, size: mark.fontSize ?? style.fontSize ?? 12,
                                           foreground: style.fontColor, background: style.color)
                }
            case .note:
                if mark.noteStyle == nil { mark.noteStyle = .init(color: style.color) }
            case .underline, .squiggly, .strikeOut, .highlight:
                if mark.markupColor == nil && mark.color == nil { mark.markupColor = style.color }
            case .stamp, .signature: break
            }
        }
        mark.nativeOriginID = nil
        mark.nativeStyle = nil
        mark.nativeStampName = nil
        mark.nativeStampSignature = nil
        return try independentSnapshot(mark, page: page)
    }

    /// Describe library marks without constructing PDFKit pages or annotations.
    static func independentSnapshot(_ mark: ReaderPDFMark, page: Int) throws -> PDFSnapshotAnnotation? {
        guard mark.hasValidGeometry, mark.nativeOriginID == nil, mark.nativeStyle == nil else { return nil }
        if mark.textStyle != nil || mark.callout != nil {
            func ink(_ color: ReaderPDFAnnotationStyle.Color) -> PDFTextBoxStyle.Ink {
                .init(.init(red: color.red, green: color.green, blue: color.blue), alpha: color.alpha)
            }
            let style = mark.textStyle ?? ReaderPDFTextStyle()
            let leader = mark.callout?.attached(to: mark.bounds)
            let ending = PDFTextBoxStyle.Ending(rawValue: leader?.ending.rawValue ?? "None") ?? .none
            let box = try PDFTextBoxStyle(font: style.fontName ?? "", size: style.size, rotation: style.rotation,
                ink: ink(style.foreground ?? .init(red: 0, green: 0, blue: 0, alpha: 1)),
                paper: style.background.map(ink), points: leader?.points ?? [], ending: ending,
                border: leader?.borderColor.map(ink), width: leader?.width ?? 0,
                dash: leader?.borderLine?.dashes ?? [], autoFit: mark.isInlineNote)
            return .init(page: page, name: mark.id, bounds: drawingBounds(for: mark), contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: 1,
                         action: .styledText(in: mark.bounds, text: mark.contents, style: box))
        }
        if case .typed(let label) = mark.signatureAppearance {
            let ink = mark.signatureColor ?? mark.penStyle?.color ?? .init(red: 0.07, green: 0.07, blue: 0.07, alpha: 1)
            let signature = try PDFVectorStamp(name: "Signature", label: label, rotation: mark.signatureRotation ?? 0,
                                               color: .init(red: ink.red, green: ink.green, blue: ink.blue))
            return .init(page: page, name: mark.id, bounds: mark.bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: ink.alpha,
                         action: .vectorStamp(in: mark.bounds, stamp: signature))
        }
        if let stamp = mark.stamp, stamp.image == nil {
            let name = stamp.timestamp == nil ? stamp.standard?.rawValue ?? "Custom" : "Revised"
            let ink = stamp.color
            let design = try PDFVectorStamp(name: name, label: stamp.text, detail: stamp.revisionLine,
                                            rotation: stamp.rotation ?? 0,
                                            color: .init(red: ink.red, green: ink.green, blue: ink.blue))
            return .init(page: page, name: mark.id, bounds: mark.bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: ink.alpha,
                         action: .vectorStamp(in: mark.bounds, stamp: design))
        }
        if let appearance = mark.signatureAppearance ?? mark.stamp?.image {
            guard let image = appearance.image() else { return nil }
            let stamp = try PDFStampImage(image, tint: mark.signatureColor?.cgColor)
            let rotation = mark.signatureRotation ?? mark.stamp?.rotation ?? 0
            return .init(page: page, name: mark.id, bounds: mark.bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: 1,
                         action: .imageStamp(in: mark.bounds, image: stamp, signature: mark.kind == .signature, rotation: rotation))
        }
        let style = mark.shapeStyle
        let fallback: AnnotationColor = mark.isStickyNote && mark.color == nil ? .yellow : resolvedPreviewColor(for: mark)
        let stroke = mark.signatureColor ?? mark.penStyle?.color ?? style?.stroke ?? mark.noteStyle?.color
        guard let rgb = stroke ?? components(fallback) else { return nil }
        let color = PDFInkColor(red: Double(rgb.red), green: Double(rgb.green), blue: Double(rgb.blue))
        let opacity = rgb.alpha * (style?.opacity ?? mark.penStyle?.opacity ?? 1)
        let action: PDFPageEdit
        var drawing: PDFSnapshotDrawing?
        let bounds = drawingBounds(for: mark)
        switch mark.kind {
        case .note:
            action = .note(at: CGPoint(x: bounds.midX, y: bounds.midY), text: mark.contents, color: color)
        case .highlight, .underline, .strikeOut, .squiggly:
            let kind: PDFMarkupStyle = switch mark.kind {
            case .highlight: .highlight
            case .underline: .underline
            case .strikeOut: .strikeOut
            default: .squiggly
            }
            action = try PDFSnapshotAnnotation.markup(kind, points: markupQuadrilaterals(for: mark), color: color)
        case .ink, .signature:
            guard let paths = mark.paths else { return nil }
            let width = mark.penStyle?.width ?? (mark.kind == .signature ? 1.8 : 2.2)
            action = .ink(paths: paths, width: width, color: color)
            let outline = ReaderPDFPenDrawing.outlines(paths, width: width, variable: mark.penStyle?.variableWidth == true)
            drawing = try PDFSnapshotDrawing(action: action, path: outline, stroke: true)
        case .rectangle, .ellipse, .arrow:
            let shape = style ?? ReaderPDFShapeStyle(width: 2, stroke: rgb)
            let width = shape.width
            let endpoints = mark.paths?.first ?? []
            let path: CGPath
            var heads = [CGPath]()
            var border: CGPath?
            var closed = true
            var dashes = shape.line.dashes
            if let vertex = mark.vertexShape {
                closed = vertex.closed
                path = vertexOutline(vertex, style: shape)
                action = .polyline(points: vertex.points, closed: closed, width: width, color: color)
            } else {
                path = ReaderPDFShapeDrawing.outline(mark.kind, style: shape, bounds: bounds, endpoints: endpoints)
                dashes = dashes.map { $0 * max(1, width / 2) }
                if mark.kind == .arrow {
                    guard endpoints.count == 2, endpoints[0] != endpoints[1] else { return nil }
                    closed = false
                    heads = ReaderPDFShapeDrawing.arrowheads(endpoints, ends: shape.ends, width: width)
                    action = .line(from: endpoints[0], to: endpoints[1], arrow: !heads.isEmpty, width: width, color: color)
                } else {
                    action = mark.kind == .rectangle ? .square(bounds, width: width, color: color)
                                                     : .ellipse(bounds, width: width, color: color)
                }
                if shape.line == .scalloped && !(mark.kind == .rectangle && shape.cloud != nil) {
                    let intensity = shape.cloud.map { 1 + $0.intensity / 2 } ?? 1
                    let spacing = max(4, width * 2 * intensity, max(bounds.width, bounds.height) / 120)
                    border = ReaderPDFShapeDrawing.scallopedBorder(mark.kind, bounds: path.boundingBox,
                                                                   endpoints: endpoints, spacing: spacing)
                }
            }
            let fill = closed ? shape.fill : nil
            let pattern = closed && shape.pattern != .none
                ? ReaderPDFShapeDrawing.patternPath(shape.pattern, in: path.boundingBoxOfPath, rotation: shape.patternRotation ?? 0)
                : nil
            guard shape.stroke != nil || fill != nil || pattern != nil else { return nil }
            drawing = try PDFSnapshotDrawing(action: action, path: path, border: border, heads: heads,
                stroke: shape.stroke != nil, fill: fill.map { .init(red: $0.red, green: $0.green, blue: $0.blue) },
                fillOpacity: shape.opacity * (fill?.alpha ?? 1), dashes: dashes,
                cloud: shape.line == .scalloped ? shape.cloud?.intensity : nil, pattern: pattern,
                dots: shape.pattern == .dots || shape.pattern == .stipple,
                patternOpacity: mark.vertexShape == nil ? shape.opacity * 0.3 : opacity)
        case .textBox:
            if let size = mark.fontSize, !mark.contents.isEmpty {
                action = .freeText(in: bounds, text: mark.contents, size: size, color: color)
            } else {
                action = try .styledText(in: bounds, text: mark.contents,
                    style: PDFTextBoxStyle(size: mark.fontSize ?? 13, ink: .init(color, alpha: rgb.alpha)))
            }
        case .stamp: return nil
        }
        if let drawing {
            return .init(page: page, name: mark.id, bounds: bounds, contents: mark.contents,
                         author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: opacity, drawing: drawing)
        }
        return .init(page: page, name: mark.id, bounds: bounds, contents: mark.contents,
                     author: mark.author ?? "Synomancer", modified: mark.displayDate, opacity: opacity, action: action)
    }

    static func annotation(for mark: ReaderPDFMark, on page: PDFPage? = nil,
                           forReading: Bool = false, authoredStamp: AuthoredStamp? = nil) -> PDFAnnotation? {
        guard mark.hasValidGeometry else { return nil }
        let inlineNote = mark.isInlineNote && page != nil
        let textStyle = mark.textStyle ?? ((inlineNote || mark.callout != nil) ? ReaderPDFTextStyle() : nil)
        let shapeStyle = mark.shapeStyle ?? (mark.kind == .arrow && mark.nativeOriginID == nil
            ? ReaderPDFShapeDrawing.style(for: mark, stroke: components(defaultColor(for: mark))) : nil)
        let waveRegions = mark.kind == .squiggly ? markupTextRegions(for: mark) : []
        let bounds = if mark.callout != nil || mark.vertexShape != nil {
            drawingBounds(for: mark)
        } else if let textStyle, let page {
            inlineTextBounds(for: mark.contents, style: textStyle, anchor: mark.bounds,
                             in: page.bounds(for: .cropBox), resizeWidth: inlineNote && mark.bounds.width <= 24)
        } else if !waveRegions.isEmpty {
            waveRegions.reduce(mark.bounds) { $0.union(ReaderPDFUnderlineWave(region: $1).paintedBounds) }
        } else { mark.bounds }
        let subtype: PDFAnnotationSubtype = switch mark.kind {
        case .rectangle where mark.vertexShape != nil:
            PDFAnnotationSubtype(rawValue: mark.vertexShape?.closed == true ? "/Polygon" : "/PolyLine")
        case .highlight: .highlight
        case .underline: .underline
        case .squiggly: squigglySubtype
        case .strikeOut: .strikeOut
        case .note: inlineNote ? .freeText : .text
        case .ink: .ink
        case .signature: mark.signatureAppearance == nil ? .ink : .stamp
        case .rectangle: .square
        case .ellipse: .circle
        case .arrow: .line
        case .textBox: .freeText
        case .stamp: .stamp
        }
        let annotation: PDFAnnotation
        if let appearance = mark.signatureAppearance {
            let signature = ReaderPDFImageOrTypedSignature(bounds: bounds, forType: subtype, withProperties: nil)
            signature.appearance = appearance
            signature.ink = mark.penStyle?.color?.cgColor ?? CGColor(gray: 0.07, alpha: 1)
            signature.rotation = mark.signatureRotation ?? 0
            if case .image = appearance { signature.tint = mark.signatureColor?.cgColor }
            else if let color = mark.signatureColor { signature.ink = color.cgColor }
            signature.stampName = "Signature"
            annotation = signature
        } else if let stamp = mark.stamp {
            let rubberStamp = ReaderPDFRubberStamp(bounds: bounds, forType: subtype, withProperties: nil)
            rubberStamp.stamp = stamp
            rubberStamp.stampName = mark.nativeStampName ?? stamp.standard?.rawValue ?? "Custom"
            rubberStamp.isSignature = mark.isHandwrittenSignature
            rubberStamp.signatureTint = mark.signatureColor?.cgColor
            if mark.nativeStampName != nil, authoredStamp?.annotation.hasAppearanceStream == true {
                rubberStamp.authored = authoredStamp
            }
            if mark.nativeStampSignature == true {
                _ = rubberStamp.setValue(NSNumber(value: 1), forAnnotationKey: PDFAnnotationKey(rawValue: "/ReaddleSignType"))
                _ = rubberStamp.setValue(stamp.text, forAnnotationKey: PDFAnnotationKey(rawValue: "/ReaddleStampText"))
            }
            annotation = rubberStamp
        } else if mark.isStickyNote, forReading || mark.nativeOriginID == nil || mark.noteStyle != nil {
            annotation = ReaderPDFStickyNote(bounds: bounds, forType: subtype, withProperties: nil)
        } else if mark.kind == .ink || mark.kind == .signature {
            let pen = ReaderPDFStyledPen(bounds: bounds, forType: subtype, withProperties: nil)
            var style = mark.penStyle ?? ReaderPDFPenStyle()
            if let color = mark.signatureColor { style.color = color }
            pen.style = style
            pen.strokes = mark.paths ?? []
            annotation = pen
        } else if mark.kind == .squiggly {
            let underline = ReaderPDFWavyUnderline(bounds: bounds, forType: subtype, withProperties: nil)
            underline.regions = waveRegions
            underline.pageQuadrilaterals = markupQuadrilaterals(for: mark)
            annotation = underline
        } else if let callout = mark.callout?.attached(to: mark.bounds) {
            let text = ReaderPDFCalloutAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
            text.callout = callout
            text.isImported = mark.nativeOriginID != nil
            text.textBounds = mark.bounds
            annotation = text
        } else if let geometry = mark.vertexShape {
            let shape = ReaderPDFVertexAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
            shape.geometry = geometry
            shape.style = shapeStyle ?? ReaderPDFShapeStyle()
            annotation = shape
        } else if let shapeStyle {
            let shape = ReaderPDFStyledShape(bounds: bounds, forType: subtype, withProperties: nil)
            shape.shape = mark.kind
            shape.style = shapeStyle
            shape.endpoints = mark.paths?.first ?? []
            annotation = shape
        } else if let textStyle, subtype == .freeText, page != nil || textStyle.rotation != 0 {
            let text = ReaderPDFStyledFreeText(bounds: bounds, forType: subtype, withProperties: nil)
            text.rotation = textStyle.rotation
            annotation = text
        } else if subtype == .freeText, forReading, mark.nativeOriginID != nil,
                  mark.nativeStyle?.lineWidth == 0 {
            let text = ReaderPDFStyledFreeText(bounds: bounds, forType: subtype, withProperties: nil)
            text.usesOriginalBounds = true
            annotation = text
        } else {
            annotation = PDFAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
        }
        annotation.shouldPrint = true
        annotation.userName = mark.author ?? "Synomancer"
        annotation.modificationDate = mark.displayDate
        _ = annotation.setValue(mark.id, forAnnotationKey: .name)
        let strokeColor = mark.isStickyNote && mark.color == nil ? .yellow : defaultColor(for: mark)
        annotation.color = strokeColor

        annotation.contents = mark.contents.isEmpty ? nil : mark.contents
        switch mark.kind {
        case .textBox:
            annotation.contents = mark.contents
            let size = mark.fontSize ?? textSize(for: mark.contents, in: mark.bounds) ?? 8
            annotation.font = .systemFont(ofSize: size)
            annotation.fontColor = strokeColor
            annotation.color = .clear
        case .ink, .signature:
            if mark.signatureAppearance == nil {
                annotation.border = border(width: mark.penStyle?.width ?? (mark.kind == .signature ? 1.8 : 2.2))
            }
            for stroke in mark.paths ?? [] {
                let path = AnnotationPath()
                path.move(to: local(stroke[0], in: mark.bounds))
                for point in stroke.dropFirst() {
                    #if os(macOS)
                    path.line(to: local(point, in: mark.bounds))
                    #else
                    path.addLine(to: local(point, in: mark.bounds))
                    #endif
                }
                annotation.add(path)
            }
        case .rectangle, .ellipse:
            annotation.border = border(width: 2)
        case .arrow:
            guard let endpoints = mark.paths?.first else { return nil }
            annotation.border = border(width: 2)
            annotation.startPoint = local(endpoints[0], in: mark.bounds)
            annotation.endPoint = local(endpoints[1], in: mark.bounds)
            annotation.endLineStyle = .openArrow
        case .highlight, .underline, .strikeOut, .squiggly:
            annotation.quadrilateralPoints = markupQuadrilaterals(for: mark).map { value(for: local($0, in: bounds)) }
            if mark.kind == .squiggly { annotation.border = border(width: 0) }
        case .note:
            break
        case .stamp:
            annotation.color = mark.stamp.map { platformColor($0.color) } ?? .clear
        }
        if var style = mark.nativeStyle {
            if let pen = mark.penStyle { style.lineWidth = pen.width }
            apply(style, to: annotation, mark: mark, strokeColor: strokeColor)
        }
        if mark.markupColor != nil { annotation.color = strokeColor }
        if mark.kind == .highlight { annotation.color = readableHighlightColor(annotation.color) }
        if let textStyle, subtype == .freeText {
            annotation.font = textStyle.fontName.flatMap { AnnotationFont(name: $0, size: textStyle.size) }
                ?? .systemFont(ofSize: textStyle.size)
            annotation.fontColor = textStyle.foreground.map(platformColor) ?? .black
            annotation.color = textStyle.background.map(platformColor) ?? .clear
            annotation.border = border(width: mark.callout?.width ?? 0)
        }
        if let style = shapeStyle {
            annotation.color = style.stroke.map(platformColor) ?? .clear
            annotation.interiorColor = style.fill.map(platformColor)
            annotation.border = border(width: style.width)
            if !style.line.dashes.isEmpty {
                annotation.border?.style = .dashed
                annotation.border?.dashPattern = style.line.dashes.map { NSNumber(value: Double($0)) }
            }
            if mark.kind == .arrow {
                annotation.startLineStyle = style.ends == .doubleArrow ? .closedArrow : .none
                annotation.endLineStyle = style.ends == .none ? .none : .closedArrow
                annotation.interiorColor = style.stroke.map(platformColor)
            }
        }
        if let style = mark.penStyle {
            let color = style.color.map(platformColor) ?? .systemRed
            annotation.color = color.withAlphaComponent(color.cgColor.alpha * style.opacity)
        }
        if let color = mark.signatureColor { annotation.color = platformColor(color) }
        if let style = mark.noteStyle {
            if mark.nativeStyle?.noteIcon == nil { annotation.iconType = .comment }
            annotation.color = style.color.map(platformColor) ?? .yellow
        }
        if forReading, mark.kind.isTextMarkup {
            annotation.contents = nil
            // The PDF ReadOnly flag leaves the mark visible while disabling annotation interaction.
            setMarkupReadOnly(true, in: annotation)
        }
        return annotation
    }

    private static func markupQuadrilaterals(for mark: ReaderPDFMark) -> [CGPoint] {
        let bounds = mark.bounds
        return mark.quadrilateralPoints ?? [
            CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY),
            CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY)
        ]
    }

    static func contains(_ point: CGPoint, in mark: ReaderPDFMark, bounds: CGRect, tolerance: CGFloat) -> Bool {
        if let callout = mark.callout?.attached(to: mark.bounds) {
            return mark.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
                || vertexPath(callout.points, closed: false).copy(strokingWithWidth: callout.width + 2 * tolerance,
                    lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
                || calloutArrowhead(callout).contains { $0.contains(point) }
        }
        if let shape = mark.vertexShape {
            let outline = vertexOutline(shape, style: mark.shapeStyle ?? ReaderPDFShapeStyle())
            if shape.closed, outline.contains(point) { return true }
            return outline.copy(strokingWithWidth: (mark.shapeStyle?.width ?? 2) + 2 * tolerance,
                                lineCap: .round, lineJoin: .round, miterLimit: 1).contains(point)
        }
        switch mark.kind {
        case .note, .textBox, .stamp:
            return bounds.contains(point)
        case .rectangle, .ellipse, .arrow:
            return ReaderPDFShapeDrawing.contains(point, in: mark, tolerance: tolerance)
        case .signature where mark.signatureAppearance != nil:
            return bounds.contains(point)
        case .ink, .signature:
            let width = mark.penStyle?.width ?? mark.nativeStyle?.lineWidth ?? 2.2
            let margin = width / 2 + tolerance
            guard bounds.insetBy(dx: -margin, dy: -margin).contains(point), let paths = mark.paths else { return false }
            return ReaderPDFPenDrawing.contains(point, in: paths, width: width + 2 * tolerance)
        case .squiggly:
            return markupTextRegions(for: mark).contains {
                let painted = ReaderPDFUnderlineWave(region: $0).paintedBounds
                return $0.union(painted).insetBy(dx: -tolerance, dy: -tolerance).contains(point)
            }
        case .highlight, .underline, .strikeOut:
            return markupTextRegions(for: mark).contains { $0.insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
        }
    }

    static func drawStamp(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext, showsFrame: Bool = true) {
        context.saveGState()
        defer { context.restoreGState() }
        let bounds = stampDrawingFrame(in: bounds, rotation: stamp.rotation ?? 0, context: context)
        if let image = stamp.image?.image() {
            context.draw(image, in: bounds)
            return
        }
        guard bounds.width > 2, bounds.height > 2 else { return }
        if stamp.timestamp != nil {
            drawRevisionStamp(stamp, in: bounds, context: context)
            return
        }
        if showsFrame {
            switch stamp.standard {
            case .check, .cross, .blackCheck, .blackCross:
                drawStampSymbol(stamp, in: bounds, context: context)
                return
            case .witness, .initialHere, .signHere:
                drawStampTag(stamp, in: bounds, context: context)
                return
            case .revised:
                drawRevisionStamp(stamp, in: bounds, context: context)
                return
            default:
                break
            }
        }

        let ink = stamp.color.cgColor
        let lineWidth = max(0.6, bounds.height * 0.045)
        let frame = bounds.insetBy(dx: lineWidth, dy: lineWidth)
        if showsFrame {
            let radius = frame.height * 0.18
            let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
            drawStampFrame(outline, fill: CGColor(srgbRed: 0.97, green: 0.97, blue: 0.96, alpha: 1),
                           border: ink, width: lineWidth, context: context)
        }
        drawStampText(stamp.text, size: frame.height * 0.55, color: ink,
                      in: frame.insetBy(dx: frame.width * 0.06, dy: 0), context: context)
    }

    fileprivate static func stampDrawingFrame(in bounds: CGRect, rotation: Int, context: CGContext) -> CGRect {
        guard rotation != 0 else { return bounds }
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: CGFloat(rotation) * .pi / 180)
        let size = rotation.isMultiple(of: 180) ? bounds.size : CGSize(width: bounds.height, height: bounds.width)
        return CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    }

    static func rotatingStamp(_ mark: ReaderPDFMark, by degrees: Int, on page: PDFPage) -> ReaderPDFMark? {
        guard mark.kind == .stamp else { return nil }
        return rotatingAnnotation(mark, by: degrees, on: page)
    }

    static func rotatingAnnotation(_ mark: ReaderPDFMark, by degrees: Int, on page: PDFPage) -> ReaderPDFMark? {
        guard [-90, 90, 180].contains(degrees),
              mark.kind.hasDrawingHandles || mark.kind == .textBox || mark.isInlineNote else { return nil }
        let paper = page.bounds(for: .cropBox)
        let old = annotation(for: mark, on: page)?.bounds ?? mark.bounds
        let sideways = !degrees.isMultiple(of: 180)
        let width = sideways ? old.height : old.width
        let height = sideways ? old.width : old.height
        let scale = min(1, paper.width / width, paper.height / height)
        let size = CGSize(width: width * scale, height: height * scale)
        let x = max(paper.minX, min(paper.maxX - size.width, old.midX - size.width / 2))
        let y = max(paper.minY, min(paper.maxY - size.height, old.midY - size.height / 2))
        var updated = mark
        updated.bounds = CGRect(origin: CGPoint(x: x, y: y), size: size)
        if var stamp = mark.stamp {
            stamp.rotation = ((stamp.rotation ?? 0) + degrees + 360) % 360
            updated.stamp = stamp
        } else if mark.signatureAppearance != nil {
            updated.signatureRotation = ((mark.signatureRotation ?? 0) + degrees + 360) % 360
        } else if mark.kind == .textBox || mark.isInlineNote {
            var style = mark.textStyle ?? ReaderPDFTextStyle(fontName: mark.nativeStyle?.fontName,
                size: min(144, max(4, mark.fontSize ?? mark.nativeStyle?.fontSize ?? 13)),
                foreground: mark.nativeStyle?.fontColor, background: mark.nativeStyle?.color)
            style.rotation = (style.rotation + degrees + 360) % 360
            updated.bounds = textResizeAnchor(updated.bounds, sideways: !style.rotation.isMultiple(of: 180))
            updated.textStyle = style
        } else if let paths = mark.paths {
            let transform = CGAffineTransform(rotationAngle: CGFloat(degrees) * .pi / 180)
            let bounds = updated.bounds
            updated.paths = paths.map { path in
                path.map { point in
                    let moved = CGPoint(x: point.x - old.midX, y: point.y - old.midY).applying(transform)
                    return CGPoint(x: min(bounds.maxX, max(bounds.minX, bounds.midX + moved.x * scale)),
                                   y: min(bounds.maxY, max(bounds.minY, bounds.midY + moved.y * scale)))
                }
            }
        }
        return updated.hasValidGeometry ? updated : nil
    }

    static func flippingArrow(_ mark: ReaderPDFMark) -> ReaderPDFMark? {
        guard mark.kind == .arrow, let endpoints = mark.paths?.first, endpoints.count == 2,
              ReaderPDFShapeDrawing.style(for: mark, stroke: nil).ends == .arrow else { return nil }
        var updated = mark
        updated.paths = [Array(endpoints.reversed())]
        return updated
    }

    static func applyStacking(_ ordered: [(ReaderPDFMark, PDFAnnotation)], on page: PDFPage) {
        let desired = ordered.sorted { ReaderPDFMark.stacksBefore($0.0, $1.0) }.map(\.1)
        let managed = Set(desired)
        guard page.annotations.filter({ managed.contains($0) }) != desired else { return }
        for annotation in desired { page.removeAnnotation(annotation) }
        for annotation in desired { page.addAnnotation(annotation) }
    }

    static func croppingImageStamp(_ mark: ReaderPDFMark, to crop: CGRect, on page: PDFPage) throws -> ReaderPDFMark {
        guard mark.kind == .stamp, var stamp = mark.stamp, let source = stamp.image?.image() else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let width = CGFloat(source.width)
        let height = CGFloat(source.height)
        let rotation = stamp.rotation ?? 0
        let quarterTurns = ((rotation - page.rotation) / 90 % 4 + 4) % 4
        let inverse: CGAffineTransform = switch quarterTurns {
        case 1: .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        case 2: .init(scaleX: -1, y: -1)
        case 3: .init(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        default: .identity
        }
        let centered = CGRect(x: crop.minX - 0.5, y: 0.5 - crop.maxY, width: crop.width, height: crop.height)
        let sourceCrop = centered.applying(inverse)
        let rect = CGRect(x: (sourceCrop.minX + 0.5) * width, y: (0.5 - sourceCrop.maxY) * height,
                          width: sourceCrop.width * width, height: sourceCrop.height * height).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !rect.isEmpty, let pixels = source.cropping(to: rect),
              let appearance = ReaderPDFSignatureAppearance.importingImage(try ReaderPDFPageContent.pngData(for: pixels))
        else { throw ReaderFailure.unsupportedPDFEdit }
        let size = rotation.isMultiple(of: 180) ? mark.bounds.size : CGSize(width: mark.bounds.height, height: mark.bounds.width)
        let retained = CGRect(x: (rect.minX / width - 0.5) * size.width,
                              y: (0.5 - rect.maxY / height) * size.height,
                              width: rect.width / width * size.width, height: rect.height / height * size.height)
        var updated = mark
        updated.bounds = retained.applying(.init(rotationAngle: CGFloat(rotation) * .pi / 180))
            .offsetBy(dx: mark.bounds.midX, dy: mark.bounds.midY)
        stamp.image = appearance
        updated.stamp = stamp
        guard updated.hasValidGeometry else { throw ReaderFailure.unsupportedPDFEdit }
        return updated
    }

    private static func drawStampSymbol(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext) {
        let size = min(bounds.width, bounds.height)
        context.translateBy(x: bounds.midX - size / 2, y: bounds.midY - size / 2)
        context.scaleBy(x: size / 100, y: size / 100)
        let symbol = CGMutablePath()
        let color = stamp.color.cgColor
        switch stamp.standard {
        case .check:
            symbol.addLines(between: [
                CGPoint(x: 10, y: 44), CGPoint(x: 24, y: 49), CGPoint(x: 36, y: 32),
                CGPoint(x: 77, y: 88), CGPoint(x: 92, y: 76), CGPoint(x: 35, y: 13)
            ])
            symbol.closeSubpath()
            drawStampFrame(symbol, fill: CGColor(srgbRed: 0.50, green: 0.67, blue: 0.32, alpha: 1),
                           border: color, width: 4.5, context: context)
        case .cross:
            symbol.addLines(between: [
                CGPoint(x: 15, y: 26), CGPoint(x: 39, y: 50), CGPoint(x: 15, y: 74), CGPoint(x: 26, y: 85),
                CGPoint(x: 50, y: 61), CGPoint(x: 74, y: 85), CGPoint(x: 85, y: 74), CGPoint(x: 61, y: 50),
                CGPoint(x: 85, y: 26), CGPoint(x: 74, y: 15), CGPoint(x: 50, y: 39), CGPoint(x: 26, y: 15)
            ])
            symbol.closeSubpath()
            drawStampFrame(symbol, fill: CGColor(srgbRed: 0.88, green: 0.29, blue: 0.22, alpha: 1),
                           border: color, width: 4.5, context: context)
        case .blackCheck:
            symbol.move(to: CGPoint(x: 22, y: 47))
            symbol.addQuadCurve(to: CGPoint(x: 28, y: 25), control: CGPoint(x: 22, y: 24))
            symbol.addQuadCurve(to: CGPoint(x: 79, y: 78), control: CGPoint(x: 48, y: 42))
            context.setStrokeColor(color)
            context.setLineWidth(13)
            context.setLineCap(.round)
            context.addPath(symbol)
            context.strokePath()
        case .blackCross:
            symbol.move(to: CGPoint(x: 22, y: 22))
            symbol.addLine(to: CGPoint(x: 78, y: 78))
            symbol.move(to: CGPoint(x: 22, y: 78))
            symbol.addLine(to: CGPoint(x: 78, y: 22))
            context.setStrokeColor(color)
            context.setLineWidth(9)
            context.addPath(symbol)
            context.strokePath()
        default:
            break
        }
    }

    private static func drawStampTag(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext) {
        let width = max(0.5, bounds.height * 0.035)
        let frame = bounds.insetBy(dx: width, dy: width)
        let tip = min(frame.width * 0.24, frame.height * 0.62)
        let corner = min(frame.width * 0.16, frame.height * 0.23)
        let outline = CGMutablePath()
        outline.move(to: CGPoint(x: frame.minX, y: frame.midY))
        outline.addLine(to: CGPoint(x: frame.minX + tip, y: frame.maxY))
        outline.addLine(to: CGPoint(x: frame.maxX - corner, y: frame.maxY))
        outline.addQuadCurve(to: CGPoint(x: frame.maxX, y: frame.maxY - corner),
                             control: CGPoint(x: frame.maxX, y: frame.maxY))
        outline.addLine(to: CGPoint(x: frame.maxX, y: frame.minY + corner))
        outline.addQuadCurve(to: CGPoint(x: frame.maxX - corner, y: frame.minY),
                             control: CGPoint(x: frame.maxX, y: frame.minY))
        outline.addLine(to: CGPoint(x: frame.minX + tip, y: frame.minY))
        outline.closeSubpath()
        let fill: CGColor = switch stamp.standard {
        case .witness: CGColor(srgbRed: 1, green: 0.92, blue: 0.53, alpha: 1)
        case .initialHere: CGColor(srgbRed: 0.76, green: 0.71, blue: 0.93, alpha: 1)
        default: CGColor(srgbRed: 1, green: 0.47, blue: 0.34, alpha: 1)
        }
        drawStampFrame(outline, fill: fill, border: stamp.color.cgColor, width: width, context: context)
        let label = CGRect(x: frame.minX + tip, y: frame.minY, width: frame.width - tip - corner * 0.6, height: frame.height)
        drawStampText(stamp.text, size: frame.height * 0.43, color: CGColor(gray: 0.06, alpha: 1),
                      in: label, context: context, trailing: true)
    }

    private static func drawRevisionStamp(_ stamp: ReaderPDFStamp, in bounds: CGRect, context: CGContext) {
        let width = max(0.5, bounds.height * 0.033)
        let frame = bounds.insetBy(dx: width, dy: width)
        let radius = min(frame.width, frame.height) * 0.17
        let outline = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let ink = stamp.color.cgColor
        drawStampFrame(outline, fill: CGColor(srgbRed: 0.78, green: 0.82, blue: 0.91, alpha: 1),
                       border: ink, width: width, context: context)
        let label = frame.insetBy(dx: frame.width * 0.09, dy: frame.height * 0.10)
        guard let revisionLine = stamp.revisionLine else {
            drawStampText(stamp.text, size: frame.height * 0.43, color: ink, in: label, context: context)
            return
        }
        let title = CGRect(x: label.minX, y: label.midY, width: label.width, height: label.height * 0.50)
        let time = CGRect(x: label.minX, y: label.minY, width: label.width, height: label.height * 0.42)
        drawStampText(stamp.text, size: frame.height * 0.37, color: ink, in: title, context: context)
        drawStampText(revisionLine, size: frame.height * 0.23, color: ink, in: time, context: context)
    }

    private static func drawStampFrame(_ path: CGPath, fill: CGColor, border: CGColor, width: CGFloat,
                                       context: CGContext) {
        context.setFillColor(fill)
        context.setStrokeColor(border)
        context.setLineWidth(width)
        context.setLineJoin(.round)
        context.addPath(path)
        context.drawPath(using: .fillStroke)
    }

    private static func drawStampText(_ label: String, size: CGFloat, color: CGColor, in frame: CGRect,
                                      context: CGContext, trailing: Bool = false) {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let text = NSAttributedString(string: label, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
        ])
        let line = CTLineCreateWithAttributedString(text)
        let textBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        guard !textBounds.isEmpty, !frame.isEmpty else { return }
        let scale = min(1, frame.width / textBounds.width, frame.height / textBounds.height)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: trailing ? frame.maxX : frame.midX, y: frame.midY)
        context.scaleBy(x: scale, y: scale)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: trailing ? -textBounds.maxX : -textBounds.midX, y: -textBounds.midY)
        CTLineDraw(line, context)
    }

    static func usesNoteIcon(_ annotation: PDFAnnotation) -> Bool {
        annotation is ReaderPDFStickyNote
    }

    static func drawNoteIcon(in bounds: CGRect, fill: CGColor, context: CGContext) {
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: bounds.midX - side / 2, y: bounds.midY - side / 2)
        context.scaleBy(x: side, y: side)
        context.setLineWidth(0.033)
        context.setLineJoin(.round)
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setFillColor(fill)
        let tile = CGPath(roundedRect: CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.92),
                          cornerWidth: 0.05, cornerHeight: 0.05, transform: nil)
        context.addPath(tile)
        context.drawPath(using: .fillStroke)
        let bubble = CGMutablePath()
        bubble.move(to: CGPoint(x: 0.31, y: 0.34))
        bubble.addCurve(to: CGPoint(x: 0.15, y: 0.55), control1: CGPoint(x: 0.20, y: 0.39),
                        control2: CGPoint(x: 0.15, y: 0.46))
        bubble.addCurve(to: CGPoint(x: 0.50, y: 0.80), control1: CGPoint(x: 0.15, y: 0.69),
                        control2: CGPoint(x: 0.31, y: 0.80))
        bubble.addCurve(to: CGPoint(x: 0.85, y: 0.55), control1: CGPoint(x: 0.69, y: 0.80),
                        control2: CGPoint(x: 0.85, y: 0.69))
        bubble.addCurve(to: CGPoint(x: 0.48, y: 0.30), control1: CGPoint(x: 0.85, y: 0.41),
                        control2: CGPoint(x: 0.69, y: 0.30))
        bubble.addQuadCurve(to: CGPoint(x: 0.25, y: 0.19), control: CGPoint(x: 0.38, y: 0.21))
        bubble.addQuadCurve(to: CGPoint(x: 0.31, y: 0.34), control: CGPoint(x: 0.31, y: 0.26))
        bubble.closeSubpath()
        context.setFillColor(gray: 1, alpha: 1)
        context.addPath(bubble)
        context.drawPath(using: .fillStroke)
    }

    static func markupTextRegions(for mark: ReaderPDFMark) -> [CGRect] {
        guard let points = mark.quadrilateralPoints, points.count.isMultiple(of: 4) else { return [mark.bounds] }
        let regions = stride(from: 0, to: points.count, by: 4).map { index in
            ReaderPDFStrokeGeometry.bounds(of: [Array(points[index..<(index + 4)])]).intersection(mark.bounds)
        }.filter { !$0.isEmpty }
        return regions.isEmpty ? [mark.bounds] : regions
    }

    struct MarkupParagraph {
        struct Span {
            let text: String
            let markIDs: [String]
        }

        let offset: Int
        let spans: [Span]
        let markIDs: [String]
    }

    static func markupParagraphs(for marks: [ReaderPDFMark], on page: PDFPage) -> [MarkupParagraph] {
        guard page.document?.allowsCopying == true, let source = page.string as NSString?, source.length > 0 else { return [] }
        let covered = marks.filter(\.kind.isTextMarkup).compactMap { mark -> (id: String, ranges: [NSRange])? in
            let ranges = markupTextRegions(for: mark).flatMap { region -> [NSRange] in
                guard let selection = page.selection(for: region) else { return [] }
                return (0..<selection.numberOfTextRanges(on: page)).compactMap { index in
                    let range = selection.range(at: index, on: page)
                    guard range.location < source.length, range.length > 0,
                          range.length <= source.length - range.location else { return nil }
                    return source.rangeOfComposedCharacterSequences(for: range)
                }
            }
            return ranges.isEmpty ? nil : (mark.id, ranges)
        }
        guard !covered.isEmpty else { return [] }
        return ReaderPDFBodyText.paragraphs(on: page).compactMap { paragraph in
            var spans: [MarkupParagraph.Span] = []
            var markIDs: [String] = []
            var previousText = ""
            for range in paragraph.ranges {
                guard range.lowerBound >= 0, range.upperBound <= source.length, !range.isEmpty else { continue }
                let line = source.substring(with: NSRange(range))
                let visible = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !visible.isEmpty else { continue }
                let visibleRange = (line as NSString).range(of: visible)
                let start = range.lowerBound + visibleRange.location
                let end = start + visibleRange.length
                var boundaries: Set<Int> = [start, end]
                let hits = covered.compactMap { mark -> (id: String, ranges: [NSRange])? in
                    let overlaps = mark.ranges.map { NSIntersectionRange($0, NSRange(start..<end)) }.filter { $0.length > 0 }
                    for overlap in overlaps {
                        boundaries.insert(overlap.location)
                        boundaries.insert(NSMaxRange(overlap))
                    }
                    return overlaps.isEmpty ? nil : (mark.id, overlaps)
                }
                if !previousText.isEmpty {
                    // CJK line wraps need no separator. Keep any inserted Western word space nonbreaking.
                    let nonbreakingSpace: Character = "\u{00A0}"
                    let length = previousText.utf16.count
                    ReaderTranslationText.append(visible, to: &previousText, separator: nonbreakingSpace)
                    if previousText.utf16.count > length + visibleRange.length {
                        spans.append(.init(text: String(nonbreakingSpace), markIDs: []))
                    }
                }
                previousText = visible
                let ordered = boundaries.sorted()
                for (lower, upper) in zip(ordered, ordered.dropFirst()) {
                    let ids = hits.filter { $0.ranges.contains { NSLocationInRange(lower, $0) } }.map(\.id)
                    for id in ids where !markIDs.contains(id) { markIDs.append(id) }
                    let text = source.substring(with: NSRange(lower..<upper)).replacingOccurrences(of: "\u{00AD}", with: "")
                    if !text.isEmpty { spans.append(.init(text: text, markIDs: ids)) }
                }
            }
            guard let offset = paragraph.ranges.first?.lowerBound, !markIDs.isEmpty else { return nil }
            return MarkupParagraph(offset: offset, spans: spans, markIDs: markIDs)
        }
    }

    static func markedText(for mark: ReaderPDFMark, on page: PDFPage) -> String? {
        guard mark.kind.isTextMarkup else { return nil }
        if mark.nativeOriginID == nil, !mark.contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return mark.contents
        }
        // Imported markup may use /Contents for an attached comment.
        let lines = markupTextRegions(for: mark).compactMap { region in
            page.selection(for: region)?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    static func setMarkupReadOnly(_ readOnly: Bool, in annotation: PDFAnnotation) {
        let flag = 1 << 6
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        _ = annotation.setValue(NSNumber(value: readOnly ? flags | flag : flags & ~flag), forAnnotationKey: .flags)
    }

    static func previewColor(for mark: ReaderPDFMark) -> CGColor {
        resolvedPreviewColor(for: mark).cgColor
    }

    static func previewStyleColor(for mark: ReaderPDFMark) -> ReaderPDFAnnotationStyle.Color? {
        components(resolvedPreviewColor(for: mark))
    }

    static func markupToolColor(for kind: ReaderPDFMark.Kind, selection: ReaderPDFAnnotationStyle.Color?) -> CGColor {
        let color = selection.map(platformColor) ?? (kind == .highlight ? .yellow : .systemOrange)
        return (kind == .highlight ? readableHighlightColor(color) : color).cgColor
    }

    private static let highlightOpacity: CGFloat = 0.32

    private static func readableHighlightColor(_ color: AnnotationColor) -> AnnotationColor {
        // A separately composited annotation cannot multiply against the PDF text underneath it.
        color.withAlphaComponent(min(color.cgColor.alpha, highlightOpacity))
    }

    enum MarkupColor: String, CaseIterable {
        case yellow, red, green, blue, purple

        var title: String {
            switch self {
            case .yellow: String(appLocalized: "Yellow")
            case .red: String(appLocalized: "Red")
            case .green: String(appLocalized: "Green")
            case .blue: String(appLocalized: "Blue")
            case .purple: String(appLocalized: "Purple")
            }
        }

        func applying(to mark: ReaderPDFMark) -> ReaderPDFMark {
            let alpha = mark.markupColor?.alpha ?? mark.nativeStyle?.color?.alpha ?? (mark.kind == .highlight ? highlightOpacity : 1)
            var updated = mark
            updated.markupColor = switch self {
            case .yellow: .init(red: 1, green: 0.83, blue: 0.09, alpha: alpha)
            case .red: .init(red: 1, green: 0.22, blue: 0.28, alpha: alpha)
            case .green: .init(red: 0.20, green: 0.72, blue: 0.40, alpha: alpha)
            case .blue: .init(red: 0.12, green: 0.51, blue: 0.94, alpha: alpha)
            case .purple: .init(red: 0.62, green: 0.35, blue: 0.91, alpha: alpha)
            }
            return updated
        }
    }

    static func filterColor(for mark: ReaderPDFMark) -> Int? {
        guard let color = mark.stamp?.color ?? mark.signatureColor ?? mark.noteStyle?.color
                ?? mark.shapeStyle?.stroke ?? mark.penStyle?.color ?? mark.textStyle?.foreground
                ?? previewStyleColor(for: mark) else { return nil }
        guard color.isValid else { return nil }
        let red = Int((color.red * 255).rounded())
        let green = Int((color.green * 255).rounded())
        let blue = Int((color.blue * 255).rounded())
        return red << 16 | green << 8 | blue
    }

    static func matchesSearch(_ query: String, mark: ReaderPDFMark, allowsCopying: Bool,
                              excerpt: @autoclosure () -> String?) -> Bool {
        if mark.kind.hasEditableText || (mark.kind.isTextMarkup && mark.nativeOriginID != nil) {
            if mark.contents.localizedStandardContains(query) { return true }
        }
        return allowsCopying && mark.kind.isTextMarkup && excerpt()?.localizedStandardContains(query) == true
    }

    private static func resolvedPreviewColor(for mark: ReaderPDFMark) -> AnnotationColor {
        let nativeColor = mark.color == nil ? mark.nativeStyle?.color : nil
        let color = (mark.markupColor ?? nativeColor).map(platformColor) ?? defaultColor(for: mark)
        return mark.kind == .highlight ? readableHighlightColor(color) : color
    }

    private static func defaultColor(for mark: ReaderPDFMark) -> AnnotationColor {
        if let color = mark.markupColor { return platformColor(color) }
        return switch mark.color {
        case .black: .black
        case .blue: .systemBlue
        case .red: .systemRed
        case .green: .systemGreen
        case nil: mark.kind == .highlight ? .yellow : .systemOrange
        }
    }

    private static func apply(_ style: ReaderPDFAnnotationStyle, to annotation: PDFAnnotation,
                              mark: ReaderPDFMark, strokeColor: AnnotationColor) {
        annotation.userName = mark.author ?? style.author
        annotation.shouldDisplay = style.displayed
        annotation.shouldPrint = style.printed
        if mark.color == nil, let color = style.color { annotation.color = platformColor(color) }
        if let color = style.interiorColor { annotation.interiorColor = platformColor(color) }
        if let raw = style.noteIcon, let icon = PDFTextAnnotationIconType(rawValue: raw) { annotation.iconType = icon }
        if let raw = style.startLine, let line = PDFLineStyle(rawValue: raw) { annotation.startLineStyle = line }
        if let raw = style.endLine, let line = PDFLineStyle(rawValue: raw) { annotation.endLineStyle = line }
        if let width = style.lineWidth {
            let nativeBorder = border(width: width)
            if let raw = style.borderStyle, let mode = PDFBorderStyle(rawValue: raw) { nativeBorder.style = mode }
            nativeBorder.dashPattern = style.dashPattern?.map { NSNumber(value: Double($0)) }
            annotation.border = nativeBorder
        }
        if mark.kind == .textBox {
            if let alignment = style.alignment.flatMap(NSTextAlignment.init(rawValue:)) {
                annotation.alignment = alignment
            }
            let size = mark.fontSize ?? style.fontSize ?? 12
            annotation.font = style.fontName.flatMap { AnnotationFont(name: $0, size: size) }
                ?? AnnotationFont.systemFont(ofSize: size)
            annotation.fontColor = mark.color == nil ? style.fontColor.map(platformColor) ?? strokeColor : strokeColor
        }
    }

    fileprivate static func components(_ color: AnnotationColor) -> ReaderPDFAnnotationStyle.Color? {
        let rgb: AnnotationColor
        #if os(macOS)
        guard let converted = color.usingColorSpace(.sRGB) else { return nil }
        rgb = converted
        #else
        rgb = color
        #endif
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        #if os(macOS)
        rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        #else
        guard rgb.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        #endif
        return .init(red: red, green: green, blue: blue, alpha: alpha)
    }

    private static func platformColor(_ color: ReaderPDFAnnotationStyle.Color) -> AnnotationColor {
        AnnotationColor(red: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }

    private static func inkPoints(_ path: AnnotationPath, in bounds: CGRect) -> [CGPoint]? {
        var points: [CGPoint] = []
        var valid = true
        path.cgPath.applyWithBlock { element in
            guard valid, points.count < ReaderPDFMark.maximumPathPoints else { valid = false; return }
            let type = element.pointee.type
            guard type == (points.isEmpty ? .moveToPoint : .addLineToPoint) else { valid = false; return }
            points.append(pagePoint(element.pointee.points[0], in: bounds))
        }
        return valid && points.count >= 2 ? points : nil
    }

    private static func nativeInkPaths(_ annotation: PDFAnnotation?, in bounds: CGRect,
                                       dictionary: CGPDFDictionaryRef?) -> [[CGPoint]]? {
        // PDFKit converts /InkList to annotation-relative Beziers and can omit single-point strokes.
        // Use the raw page-space coordinates when the dictionary matches this annotation.
        var raw: CGPDFArrayRef?
        var rect: CGPDFArrayRef?
        var subtype: UnsafePointer<CChar>?
        if let dictionary, CGPDFDictionaryGetName(dictionary, "Subtype", &subtype),
           let subtype, String(cString: subtype) == "Ink",
           CGPDFDictionaryGetArray(dictionary, "Rect", &rect), let rect, CGPDFArrayGetCount(rect) == 4,
           CGPDFDictionaryGetArray(dictionary, "InkList", &raw), let raw, (1...64).contains(CGPDFArrayGetCount(raw)) {
            let edges = [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY]
            guard edges.indices.allSatisfy({ index in
                var value: CGPDFReal = 0
                return CGPDFArrayGetNumber(rect, index, &value) && abs(value - edges[index]) <= 0.002
            }) else { return nil }
            let count = CGPDFArrayGetCount(raw)
            var remaining = ReaderPDFMark.maximumPathPoints
            var strokes: [[CGPoint]] = []
            for index in 0..<count {
                var stroke: CGPDFArrayRef?
                guard CGPDFArrayGetArray(raw, index, &stroke), let stroke else { return nil }
                let coordinates = CGPDFArrayGetCount(stroke)
                guard coordinates >= 2, coordinates.isMultiple(of: 2) else { return nil }
                let total = coordinates / 2
                let maximum = min(max(2, remaining / (count - index)), max(2, total))
                var samples: [CGPoint] = []
                for position in 0..<maximum {
                    let offset = 2 * (position * (total - 1) / (maximum - 1))
                    var x: CGPDFReal = 0
                    var y: CGPDFReal = 0
                    guard CGPDFArrayGetNumber(stroke, offset, &x), CGPDFArrayGetNumber(stroke, offset + 1, &y)
                    else { return nil }
                    samples.append(CGPoint(x: x, y: y))
                }
                strokes.append(samples)
                remaining -= maximum
            }
            return strokes
        }
        guard let paths = annotation?.paths, !paths.isEmpty, paths.count <= 64 else { return nil }
        let strokes = paths.compactMap { inkPoints($0, in: bounds) }
        return strokes.count == paths.count ? strokes : nil
    }

    private static func normalizedInkPaths(_ paths: [[CGPoint]], in bounds: CGRect, lineWidth: CGFloat,
                                           recoversOutsideBounds: Bool) -> [[CGPoint]]? {
        guard !bounds.isEmpty, paths.joined().allSatisfy({
            $0.x.isFinite && $0.y.isFinite && abs($0.x) <= 10_000_000 && abs($0.y) <= 10_000_000
        }) else { return nil }
        let margin = max(1, lineWidth / 2)
        let limit = bounds.insetBy(dx: -margin, dy: -margin)
        if paths.joined().allSatisfy({ $0.x >= limit.minX && $0.x <= limit.maxX
            && $0.y >= limit.minY && $0.y <= limit.maxY }) {
            return paths.map { stroke in
                stroke.map { CGPoint(x: min(bounds.maxX, max(bounds.minX, $0.x)),
                                     y: min(bounds.maxY, max(bounds.minY, $0.y))) }
            }
        }
        guard recoversOutsideBounds else { return nil }
        // An editor can update /Rect and /AP while leaving the authored /InkList in its old coordinate range.
        // Put the editable trace inside the visible annotation rectangle without dropping or clipping the stroke.
        let inset = min(margin, min(bounds.width, bounds.height) / 4)
        let target = bounds.insetBy(dx: inset, dy: inset)
        if let fitted = ReaderPDFStrokeGeometry.fit(paths, inside: target) { return fitted }
        let center = CGPoint(x: target.midX, y: target.midY)
        return paths.map { $0.map { _ in center } }
    }

    private static func pagePoint(_ point: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: point.x + bounds.minX, y: point.y + bounds.minY)
    }

    private static func point(from value: NSValue) -> CGPoint {
        #if os(macOS)
        value.pointValue
        #else
        value.cgPointValue
        #endif
    }

    private static func value(for point: CGPoint) -> NSValue {
        #if os(macOS)
        NSValue(point: point)
        #else
        NSValue(cgPoint: point)
        #endif
    }

    static func textSize(for text: String, in bounds: CGRect) -> CGFloat? {
        guard bounds.width > 10, bounds.height > 8 else { return nil }
        let usable = CGSize(width: bounds.width - 10, height: .greatestFiniteMagnitude)
        return stride(from: CGFloat(13), through: 8, by: -0.5).first { size in
            let rect = (text as NSString).boundingRect(with: usable,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: AnnotationFont.systemFont(ofSize: size)], context: nil)
            return rect.height.rounded(.up) + 8 <= bounds.height && rect.width <= usable.width
        }
    }

    private static func inlineTextBounds(for text: String, style: ReaderPDFTextStyle, anchor: CGRect,
                                         in page: CGRect, resizeWidth: Bool) -> CGRect {
        let sideways = style.rotation % 180 != 0
        let available = sideways ? page.height : page.width
        let widthLimit = min(available, resizeWidth ? 360 : max(24, anchor.width))
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) }
            ?? .systemFont(ofSize: style.size)
        let size = styledTextSize(text, style: style, width: widthLimit)
        let textWidth = resizeWidth ? min(widthLimit, max(24, size.width.rounded(.up) + 12)) : widthLimit
        let lineHeight = (font.ascender + abs(font.descender) + font.leading).rounded(.up)
        let textHeight = min(sideways ? page.width : page.height,
                             max(24, max(size.height.rounded(.up), lineHeight) + 12))
        let width = sideways ? textHeight : textWidth
        let height = sideways ? textWidth : textHeight
        let x = min(max(anchor.minX, page.minX), page.maxX - width)
        let top = max(min(anchor.maxY, page.maxY), page.minY + height)
        return CGRect(x: x, y: top - height, width: width, height: height)
    }

    private static func styledTextSize(_ text: String, style: ReaderPDFTextStyle, width: CGFloat) -> CGSize {
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) }
            ?? .systemFont(ofSize: style.size)
        return (text as NSString).boundingRect(
            with: CGSize(width: max(1, width - 10), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).size
    }

    private static func border(width: CGFloat) -> PDFBorder {
        let border = PDFBorder()
        border.style = .solid
        border.lineWidth = width
        return border
    }

    private static func local(_ point: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: point.x - bounds.minX, y: point.y - bounds.minY)
    }
}

enum ReaderPDFStrokeGeometry {
    static func erase(_ paths: [[CGPoint]], along gesture: [CGPoint], radius: CGFloat, first: CGPoint) -> [[CGPoint]] {
        let eraserSegments = gesture.count == 1 ? [(first, first)] : Array(zip(gesture, gesture.dropFirst()))
        let squaredRadius = radius * radius
        var changed = false
        func hit(_ point: CGPoint) -> Bool {
            eraserSegments.contains { start, end in
                let dx = end.x - start.x
                let dy = end.y - start.y
                let distance = dx * dx + dy * dy
                let fraction = distance == 0 ? 0 : min(1, max(0, ((point.x - start.x) * dx + (point.y - start.y) * dy) / distance))
                let x = point.x - start.x - dx * fraction
                let y = point.y - start.y - dy * fraction
                return x * x + y * y <= squaredRadius
            }
        }
        let step = max(0.5, radius / 2)
        var fragments: [[CGPoint]] = []
        for path in paths {
            var fragment: [CGPoint] = []
            for (start, end) in zip(path, path.dropFirst()) {
                let count = min(256, max(1, Int(ceil(hypot(end.x - start.x, end.y - start.y) / step))))
                for sample in 0..<count {
                    let t = CGFloat(sample) / CGFloat(count)
                    let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                    if hit(point) {
                        changed = true
                        if fragment.count > 1 { fragments.append(fragment) }
                        fragment.removeAll(keepingCapacity: true)
                    } else {
                        fragment.append(point)
                    }
                }
            }
            if let last = path.last {
                if hit(last) { changed = true } else { fragment.append(last) }
            }
            if fragment.count > 1 { fragments.append(fragment) }
        }
        guard changed else { return paths }
        return fragments.prefix(64).map { sampled($0, maximum: ReaderPDFMark.maximumPathPoints / min(64, fragments.count)) }
    }

    static func ink(_ paths: [[CGPoint]], in crop: CGRect, padding: CGFloat = 3)
        -> (bounds: CGRect, paths: [[CGPoint]])? {
        let clamped = paths.map { path in
            path.map { point in
                CGPoint(x: min(max(point.x, crop.minX), crop.maxX), y: min(max(point.y, crop.minY), crop.maxY))
            }
        }
        let trace = bounds(of: clamped)
        guard !trace.isNull, max(trace.width, trace.height) >= 0.5 else { return nil }
        return (trace.insetBy(dx: -padding, dy: -padding).intersection(crop), clamped)
    }

    static func bounds(of paths: [[CGPoint]]) -> CGRect {
        paths.joined().reduce(CGRect.null) { bounds, point in
            bounds.union(CGRect(origin: point, size: .zero))
        }
    }

    static func sampled(_ points: [CGPoint], maximum: Int) -> [CGPoint] {
        guard maximum >= 2, points.count >= 2 else { return [] }
        guard points.count > maximum else { return points }
        return (0..<maximum).map { index in
            points[index * (points.count - 1) / (maximum - 1)]
        }
    }

    static func fit(_ paths: [[CGPoint]], inside target: CGRect) -> [[CGPoint]]? {
        let source = bounds(of: paths)
        guard !source.isNull, !target.isEmpty, max(source.width, source.height) > 0 else { return nil }
        let scale = min(target.width / max(source.width, 1), target.height / max(source.height, 1))
        guard scale.isFinite, scale > 0 else { return nil }
        return paths.map { stroke in
            stroke.map { point in
                CGPoint(x: target.midX + (point.x - source.midX) * scale,
                        y: target.midY + (point.y - source.midY) * scale)
            }
        }
    }
}
