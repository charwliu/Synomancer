import PDFKit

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
    var textHeight: CGFloat?

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        let frame = bounds
        let background = color
        context.saveGState()
        defer {
            bounds = frame
            color = background
            context.restoreGState()
        }
        context.translateBy(x: frame.midX, y: frame.midY)
        context.rotate(by: CGFloat(rotation) * .pi / 180)
        context.translateBy(x: -frame.midX, y: -frame.midY)
        if rotation % 180 != 0 {
            bounds = CGRect(x: frame.midX - frame.height / 2, y: frame.midY - frame.width / 2,
                            width: frame.height, height: frame.width)
        }
        if let textHeight {
            if background.cgColor.alpha > 0 {
                context.setFillColor(background.cgColor)
                context.fill(bounds)
                color = .clear
            }
            let padding = max(0, (bounds.height - textHeight) / 2)
            // PDFKit draws from the top edge. Keep room for its own bottom margin.
            bounds = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height - padding)
        }
        super.draw(with: box, in: context)
    }
}

private final class ReaderPDFStyledShape: PDFAnnotation {
    var shape: ReaderPDFMark.Kind = .rectangle
    var style = ReaderPDFShapeStyle()
    var endpoints: [CGPoint] = []

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        ReaderPDFShapeDrawing.draw(shape, style: style, bounds: bounds, endpoints: endpoints, in: context)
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
        stroke = min(1.55, min(region.width, region.height) / 4)
        let amplitude = min(1.35, region.height / 5)
        let left = region.minX + stroke / 2
        let width = region.width - stroke
        let baseline = region.minY + stroke / 2 + amplitude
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
                context.addLine(to: points[1])
                context.strokePath()
                continue
            }
            let last = points.count - 1
            for index in 0..<last {
                let start = points[index]
                let end = points[index + 1]
                let previous = points[max(0, index - 1)]
                let next = points[min(last, index + 2)]
                let firstControl = CGPoint(x: start.x + (end.x - previous.x) / 6,
                                           y: start.y + (end.y - previous.y) / 6)
                let secondControl = CGPoint(x: end.x + (start.x - next.x) / 6,
                                            y: end.y + (start.y - next.y) / 6)
                context.addCurve(to: end, control1: firstControl, control2: secondControl)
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
}

enum ReaderPDFShapeDrawing {
    static func draw(_ kind: ReaderPDFMark.Kind, style: ReaderPDFShapeStyle, bounds: CGRect,
                     endpoints: [CGPoint], in context: CGContext) {
        guard !bounds.isEmpty else { return }
        context.saveGState()
        context.setAlpha(style.opacity)
        defer { context.restoreGState() }
        let path: CGPath
        if kind == .arrow {
            guard endpoints.count == 2 else { return }
            let line = CGMutablePath()
            line.move(to: endpoints[0])
            line.addLine(to: endpoints[1])
            path = line
        } else {
            let inset = min(style.width / 2, min(bounds.width, bounds.height) / 4)
            let interior = bounds.insetBy(dx: inset, dy: inset)
            path = kind == .ellipse ? CGPath(ellipseIn: interior, transform: nil)
                                     : CGPath(rect: interior, transform: nil)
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
                context.setFillColor(hatchColor)
                context.setStrokeColor(hatchColor)
                drawPattern(style.pattern, in: interior, context: context)
                context.restoreGState()
            }
        }
        guard let stroke = style.stroke else { return }
        context.setStrokeColor(stroke.cgColor)
        context.setLineWidth(style.width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.setLineDash(phase: 0, lengths: style.line.dashes.map { $0 * max(1, style.width / 2) })
        if style.line == .scalloped {
            let spacing = max(4, style.width * 2, max(bounds.width, bounds.height) / 120)
            drawScallopedBorder(kind, bounds: path.boundingBox, endpoints: endpoints, spacing: spacing, context: context)
        } else {
            context.addPath(path)
        }
        context.strokePath()
        if kind == .arrow, style.ends != .none {
            context.setLineDash(phase: 0, lengths: [])
            drawArrow(from: endpoints[0], to: endpoints[1], width: style.width, in: context)
            if style.ends == .doubleArrow {
                drawArrow(from: endpoints[1], to: endpoints[0], width: style.width, in: context)
            }
        }
    }

    private static func drawScallopedBorder(_ kind: ReaderPDFMark.Kind, bounds: CGRect, endpoints: [CGPoint],
                                            spacing: CGFloat, context: CGContext) {
        func scallops(length: CGFloat, point: (CGFloat) -> CGPoint) {
            let count = max(1, Int(ceil(length / spacing)))
            context.move(to: point(0))
            for segment in 0..<count {
                let start = point(CGFloat(segment) / CGFloat(count))
                let end = point(CGFloat(segment + 1) / CGFloat(count))
                let control = CGPoint(x: (start.x + end.x + start.y - end.y) / 2,
                                      y: (start.y + end.y + end.x - start.x) / 2)
                context.addQuadCurve(to: end, control: control)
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
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, width: CGFloat, in context: CGContext) {
        let path = CGMutablePath()
        addArrowhead(from: start, to: end, width: width, to: path)
        context.addPath(path)
        context.strokePath()
    }

    private static func addArrowhead(from start: CGPoint, to end: CGPoint, width: CGFloat, to path: CGMutablePath) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let length = min(max(4, width * 3), hypot(end.x - start.x, end.y - start.y) / 3)
        for turn in [-CGFloat.pi / 6, .pi / 6] {
            path.move(to: end)
            path.addLine(to: CGPoint(x: end.x - length * cos(angle + turn), y: end.y - length * sin(angle + turn)))
        }
    }

    private static func drawPattern(_ pattern: ReaderPDFShapeStyle.Pattern, in rect: CGRect, context: CGContext) {
        let gap = max(8, max(rect.width, rect.height) / 70)
        context.setLineWidth(0.65)
        switch pattern {
        case .none: break
        case .grid:
            for x in stride(from: rect.minX, through: rect.maxX, by: gap) {
                context.move(to: CGPoint(x: x, y: rect.minY))
                context.addLine(to: CGPoint(x: x, y: rect.maxY))
            }
            for y in stride(from: rect.minY, through: rect.maxY, by: gap) {
                context.move(to: CGPoint(x: rect.minX, y: y))
                context.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            context.strokePath()
        case .dots, .stipple:
            for (row, y) in stride(from: rect.minY, through: rect.maxY, by: gap).enumerated() {
                let offset = pattern == .stipple && !row.isMultiple(of: 2) ? gap / 2 : 0
                for x in stride(from: rect.minX + offset, through: rect.maxX, by: gap) {
                    context.fillEllipse(in: CGRect(x: x, y: y, width: 1.6, height: 1.6))
                }
            }
        case .diagonal, .crosshatch:
            for x in stride(from: rect.minX - rect.height, through: rect.maxX, by: gap) {
                context.move(to: CGPoint(x: x, y: rect.minY))
                context.addLine(to: CGPoint(x: x + rect.height, y: rect.maxY))
                if pattern == .crosshatch {
                    context.move(to: CGPoint(x: x + rect.height, y: rect.minY))
                    context.addLine(to: CGPoint(x: x, y: rect.maxY))
                }
            }
            context.strokePath()
        }
    }
}

enum ReaderPDFAnnotations {
    static let originalVersion = 1
    private static let squigglySubtype = PDFAnnotationSubtype(rawValue: "/Squiggly")

    static func squigglyQuadrilaterals(_ annotation: PDFAnnotation) -> [CGPoint] {
        if let wave = annotation as? ReaderPDFWavyUnderline { return wave.pageQuadrilaterals }
        return (annotation.quadrilateralPoints ?? []).map {
            pagePoint(point(from: $0), in: annotation.bounds)
        }
    }

    static func usesPDFReaderAppearance(_ mark: ReaderPDFMark) -> Bool {
        mark.kind == .textBox || mark.kind == .squiggly || mark.kind == .ink || mark.kind.isShape
    }

    #if os(macOS)
    struct ReaderAppearance {
        let annotation: PDFAnnotation
        let source: PDFDocument?
    }

    static func readerAppearances(for annotations: [PDFAnnotation], on page: PDFPage) -> [ReaderAppearance] {
        guard !annotations.isEmpty else { return [] }
        // Round-trip only this page's changed annotation appearances, without rewriting the source book.
        let document = PDFDocument()
        let workingPage = PDFPage()
        workingPage.setBounds(page.bounds(for: .mediaBox), for: .mediaBox)
        workingPage.setBounds(page.bounds(for: .cropBox), for: .cropBox)
        workingPage.rotation = page.rotation
        document.insert(workingPage, at: 0)
        for annotation in annotations { workingPage.addAnnotation(annotation) }
        guard let raw = document.dataRepresentation(),
              let bytes = try? ReaderPDFExportData.restoringMarkupGeometry(in: raw, from: document),
              let copy = PDFDocument(data: bytes),
              let copiedPage = copy.page(at: 0) else {
            for annotation in annotations { workingPage.removeAnnotation(annotation) }
            return annotations.map { ReaderAppearance(annotation: $0, source: nil) }
        }
        let rendered = copiedPage.annotations.filter { $0.type != "Popup" }
        guard rendered.count == annotations.count, zip(rendered, annotations).allSatisfy(sameAnnotation) else {
            for annotation in annotations { workingPage.removeAnnotation(annotation) }
            return annotations.map { ReaderAppearance(annotation: $0, source: nil) }
        }
        for (appearance, original) in zip(rendered, annotations) {
            copiedPage.removeAnnotation(appearance)
            if let id = original.value(forAnnotationKey: .name) {
                _ = appearance.setValue(id, forAnnotationKey: .name)
            }
        }
        return rendered.map { ReaderAppearance(annotation: $0, source: copy) }
    }
    #endif

    static func textPlacement(at point: CGPoint, in page: CGRect) -> CGRect {
        let width = min(160, page.width)
        let height = min(34, page.height)
        return CGRect(x: min(max(page.minX, point.x), page.maxX - width),
                      y: min(max(page.minY, point.y - height), page.maxY - height),
                      width: width, height: height)
    }

    static func writeSnapshot(_ document: PDFDocument, to url: URL, pages: [String],
                              manifest: [ReaderPDFEmbeddedAnnotation], formSource: URL? = nil,
                              insertedPages: ReaderPDFInsertedPages? = nil) throws {
        try ReaderPDFExportData.writeSnapshot(of: document, to: url, formSource: formSource, insertedPages: insertedPages)
        guard !manifest.isEmpty else { return }
        guard ReaderPDFEmbeddedAnnotation.valid(manifest, on: pages),
              let written = PDFDocument(url: url), written.pageCount == document.pageCount
        else { throw ReaderFailure.unsupportedPDFEdit }

        // PDFKit can drop /NM when serializing pages that have been reordered.
        let indices = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($1, $0) })
        var repairs: [Int: [Int: String]] = [:]
        var repairedAnnotations: [String: PDFAnnotation] = [:]
        for (pageID, entries) in Dictionary(grouping: manifest, by: \.pageID) {
            guard let index = indices[pageID], let page = written.page(at: index),
                  let sourcePage = document.page(at: index) else { throw ReaderFailure.unsupportedPDFEdit }
            let actual = page.annotations
            let expected = sourcePage.annotations
            for item in entries where !actual.contains(where: { $0.value(forAnnotationKey: .name) as? String == item.name }) {
                guard let position = expected.firstIndex(where: { $0.value(forAnnotationKey: .name) as? String == item.name })
                else { throw ReaderFailure.unsupportedPDFEdit }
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
            let checked = detachSnapshot(manifest, from: proof, pages: pages)
            guard checked.count == manifest.count, repairedAnnotations.allSatisfy({ id, original in
                checked[id].map { sameAnnotation($0, original) } == true
            }) else { throw ReaderFailure.unsupportedPDFEdit }
            try repaired.write(to: url, options: .atomic)
        }
    }

    private static func sameAnnotation(_ first: PDFAnnotation, _ second: PDFAnnotation) -> Bool {
        let a = first.bounds
        let b = second.bounds
        return first.type == second.type && first.contents == second.contents
            && abs(a.minX - b.minX) < 0.002 && abs(a.minY - b.minY) < 0.002
            && abs(a.maxX - b.maxX) < 0.002 && abs(a.maxY - b.maxY) < 0.002
    }

    static func detachSnapshot(_ manifest: [ReaderPDFEmbeddedAnnotation], from document: PDFDocument,
                               pages: [String]) -> [String: PDFAnnotation] {
        var detached: [String: PDFAnnotation] = [:]
        let indices = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($1, $0) })
        for (pageID, entries) in Dictionary(grouping: manifest, by: \.pageID) {
            guard let index = indices[pageID], let page = document.page(at: index) else { continue }
            let ids = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.id) })
            for annotation in page.annotations {
                guard let name = annotation.value(forAnnotationKey: .name) as? String,
                      let id = ids[name], let type = annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                      ["Highlight", "Underline", "Squiggly", "StrikeOut", "Text", "Ink", "Square", "Circle", "Line", "FreeText"].contains(type)
                else { continue }
                if detached[id] == nil { detached[id] = annotation }
                if let popup = annotation.popup { page.removeAnnotation(popup) }
                page.removeAnnotation(annotation)
            }
        }
        return detached
    }

    static func committedRepresentation(of document: PDFDocument, pages: [String], provisional: [ReaderPDFEmbeddedAnnotation],
                                        replacingWith marks: [ReaderPDFMark], options: [PDFDocumentWriteOption: Any] = [:],
                                        formSource: URL? = nil, originalNotes: ReaderPDFOriginalNotes? = nil) throws -> Data {
        guard !provisional.isEmpty else {
            return try ReaderPDFExportData.representation(of: document, options: options, formSource: formSource,
                                                          originalNotes: originalNotes)
        }
        // PDFKit can retain removed annotations in the view's accessibility tree.
        let workspace = try ReaderBackupWorkspace()
        let source = workspace.directory.appending(path: "Source.pdf")
        try writeSnapshot(document, to: source, pages: pages, manifest: provisional, formSource: formSource)
        guard let copy = PDFDocument(url: source), copy.pageCount == document.pageCount,
              detachSnapshot(provisional, from: copy, pages: pages).count == provisional.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        for mark in marks {
            guard let index = ReaderPDFAnchor.index(in: pages, id: mark.pageID, legacyIndex: mark.pageIndex),
                  let page = copy.page(at: index), let annotation = self.annotation(for: mark, on: page) else { continue }
            page.addAnnotation(annotation)
        }
        return try ReaderPDFExportData.representation(of: copy, options: options, formSource: source,
                                                      originalNotes: originalNotes)
    }

    static func originals(on page: PDFPage, index: Int, scope: ReaderBookGeneration)
        -> [(annotation: PDFAnnotation, mark: ReaderPDFMark)] {
        let annotations = page.annotations
        let names = annotations.map { $0.value(forAnnotationKey: .name) as? String }
        let counts = Dictionary(names.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        let pageID = ReaderPDFAnchor.originalID(at: index)
        return annotations.enumerated().compactMap { offset, annotation in
            let identity: String
            if let name = names[offset], !name.isEmpty, counts[name] == 1 {
                identity = "name:\(name)"
            } else {
                identity = "index:\(offset)"
            }
            let origin = ReaderPDFMark.originalIdentity(pageID: pageID, annotation: identity)
            guard let mark = originalMark(annotation, pageID: pageID, index: index,
                                          origin: origin, scope: scope) else { return nil }
            return (annotation, mark)
        }
    }

    static func removeOriginals(from document: PDFDocument, pages: [String], scope: ReaderBookGeneration,
                                original: PDFDocument? = nil) {
        for (index, pageID) in pages.enumerated() {
            guard let originalIndex = ReaderPDFAnchor.originalIndex(of: pageID),
                  let page = document.page(at: index) else { continue }
            let candidates = originals(on: page, index: originalIndex, scope: scope)
            guard !candidates.isEmpty else { continue }
            let reference = original?.page(at: originalIndex).map {
                Dictionary(uniqueKeysWithValues: originals(on: $0, index: originalIndex, scope: scope)
                    .map { ($0.mark.id, $0.mark) })
            }
            for (annotation, mark) in candidates {
                if original != nil {
                    guard let existing = reference?[mark.id], existing.kind == mark.kind,
                          existing.contents == mark.contents, existing.bounds == mark.bounds else { continue }
                }
                if let popup = annotation.popup { page.removeAnnotation(popup) }
                page.removeAnnotation(annotation)
            }
        }
    }

    private static func originalMark(_ annotation: PDFAnnotation, pageID: String, index: Int,
                                     origin: String, scope: ReaderBookGeneration) -> ReaderPDFMark? {
        // PDF annotation flags ReadOnly, Locked and LockedContents.
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        guard flags & 0x2C0 == 0, annotation.action == nil else { return nil }
        let kind: ReaderPDFMark.Kind
        switch annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
        case "Highlight": kind = .highlight
        case "Underline": kind = .underline
        case "Squiggly": kind = .squiggly
        case "StrikeOut": kind = .strikeOut
        case "Text": kind = .note
        case "Ink": kind = .ink
        case "Square": kind = .rectangle
        case "Circle": kind = .ellipse
        case "Line": kind = .arrow
        case "FreeText": kind = .textBox
        default: return nil
        }

        let bounds = annotation.bounds
        let contents = annotation.contents ?? ""
        guard contents.utf8.count <= 32 * 1024 else { return nil }
        var mark = ReaderPDFMark(id: ReaderPDFMark.nativeID(origin, for: scope), bookID: scope.bookID,
                                 pageIndex: index, pageID: pageID, bounds: bounds, kind: kind, contents: contents,
                                 createdAt: annotation.modificationDate ?? Date(timeIntervalSince1970: 0),
                                 libraryGeneration: scope.number == 0 ? nil : scope.number, nativeOriginID: origin)
        switch kind {
        case .highlight, .underline, .strikeOut, .squiggly:
            mark.quadrilateralPoints = annotation.quadrilateralPoints?.map { pagePoint(point(from: $0), in: bounds) }
        case .ink:
            guard let strokes = annotation.paths, !strokes.isEmpty, strokes.count <= 64 else { return nil }
            var points: [[CGPoint]] = []
            for stroke in strokes {
                guard let path = inkPoints(stroke, in: bounds) else { return nil }
                points.append(path)
            }
            mark.paths = points
        case .arrow:
            mark.paths = [[pagePoint(annotation.startPoint, in: bounds), pagePoint(annotation.endPoint, in: bounds)]]
        default:
            break
        }
        let textBox = kind == .textBox
        let border = annotation.border
        mark.nativeStyle = ReaderPDFAnnotationStyle(
            color: components(annotation.color), interiorColor: annotation.interiorColor.flatMap(components),
            fontColor: textBox ? annotation.fontColor.flatMap(components) : nil,
            fontName: textBox ? annotation.font?.fontName : nil, fontSize: textBox ? annotation.font?.pointSize : nil,
            alignment: textBox ? annotation.alignment.rawValue : nil, author: annotation.userName,
            displayed: annotation.shouldDisplay, printed: annotation.shouldPrint,
            noteIcon: kind == .note ? annotation.iconType.rawValue : nil,
            startLine: kind == .arrow ? annotation.startLineStyle.rawValue : nil,
            endLine: kind == .arrow ? annotation.endLineStyle.rawValue : nil,
            lineWidth: border?.lineWidth, borderStyle: border?.style.rawValue,
            dashPattern: (border?.dashPattern as? [NSNumber])?.map { CGFloat($0.doubleValue) })
        return mark.hasValidGeometry ? mark : nil
    }

    static func annotation(for mark: ReaderPDFMark, on page: PDFPage? = nil,
                           forReading: Bool = false) -> PDFAnnotation? {
        guard mark.hasValidGeometry else { return nil }
        let textStyle = mark.textStyle
        let bounds = if let textStyle, let page {
            inlineTextBounds(for: mark.contents, style: textStyle, anchor: mark.bounds,
                             in: page.bounds(for: .cropBox))
        } else { mark.bounds }
        let subtype: PDFAnnotationSubtype = switch mark.kind {
        case .highlight: .highlight
        case .underline: .underline
        case .squiggly: squigglySubtype
        case .strikeOut: .strikeOut
        case .note: .text
        case .ink, .signature: .ink
        case .rectangle: .square
        case .ellipse: .circle
        case .arrow: .line
        case .textBox: .freeText
        }
        let annotation: PDFAnnotation
        if mark.kind == .ink || mark.kind == .signature {
            let pen = ReaderPDFStyledPen(bounds: bounds, forType: subtype, withProperties: nil)
            pen.style = mark.penStyle ?? ReaderPDFPenStyle()
            pen.strokes = mark.paths ?? []
            annotation = pen
        } else if mark.kind == .squiggly {
            let underline = ReaderPDFWavyUnderline(bounds: bounds, forType: subtype, withProperties: nil)
            underline.regions = underlineRegions(for: mark)
            underline.pageQuadrilaterals = markupQuadrilaterals(for: mark)
            annotation = underline
        } else if let shapeStyle = mark.shapeStyle {
            let shape = ReaderPDFStyledShape(bounds: bounds, forType: subtype, withProperties: nil)
            shape.shape = mark.kind
            shape.style = shapeStyle
            shape.endpoints = mark.paths?.first ?? []
            annotation = shape
        } else if let textStyle, subtype == .freeText, page != nil || textStyle.rotation != 0 {
            let text = ReaderPDFStyledFreeText(bounds: bounds, forType: subtype, withProperties: nil)
            text.rotation = textStyle.rotation
            if page != nil {
                let width = textStyle.rotation % 180 == 0 ? bounds.width : bounds.height
                text.textHeight = styledTextSize(mark.contents, style: textStyle, width: width).height.rounded(.up) + 7
            }
            annotation = text
        } else {
            annotation = PDFAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
        }
        annotation.shouldPrint = true
        annotation.userName = "Synomancer"
        _ = annotation.setValue(mark.id, forAnnotationKey: .name)
        let strokeColor = defaultColor(for: mark)
        annotation.color = mark.kind == .highlight ? strokeColor.withAlphaComponent(0.55) : strokeColor

        annotation.contents = mark.contents.isEmpty ? nil : mark.contents
        switch mark.kind {
        case .textBox:
            annotation.contents = mark.contents
            let size = mark.fontSize ?? textSize(for: mark.contents, in: mark.bounds) ?? 8
            annotation.font = .systemFont(ofSize: size)
            annotation.fontColor = strokeColor
            annotation.color = .clear
        case .ink, .signature:
            annotation.border = border(width: mark.penStyle?.width ?? (mark.kind == .signature ? 1.8 : 2.2))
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
        }
        if let style = mark.nativeStyle { apply(style, to: annotation, mark: mark, strokeColor: strokeColor) }
        if mark.markupColor != nil { annotation.color = strokeColor }
        if let textStyle, subtype == .freeText {
            annotation.font = textStyle.fontName.flatMap { AnnotationFont(name: $0, size: textStyle.size) }
                ?? .systemFont(ofSize: textStyle.size)
            annotation.fontColor = textStyle.foreground.map(platformColor) ?? .black
            annotation.color = textStyle.background.map(platformColor) ?? .clear
            annotation.border = border(width: 0)
        }
        if let style = mark.shapeStyle {
            annotation.color = style.stroke.map(platformColor) ?? .clear
            annotation.interiorColor = style.fill.map(platformColor)
            annotation.border = border(width: style.width)
            if !style.line.dashes.isEmpty {
                annotation.border?.style = .dashed
                annotation.border?.dashPattern = style.line.dashes.map { NSNumber(value: Double($0)) }
            }
            if mark.kind == .arrow {
                annotation.startLineStyle = style.ends == .doubleArrow ? .openArrow : .none
                annotation.endLineStyle = style.ends == .none ? .none : .openArrow
            }
        }
        if let style = mark.penStyle {
            let color = style.color.map(platformColor) ?? .systemRed
            annotation.color = color.withAlphaComponent(color.cgColor.alpha * style.opacity)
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

    private static func underlineRegions(for mark: ReaderPDFMark) -> [CGRect] {
        guard let points = mark.quadrilateralPoints else { return [mark.bounds] }
        let regions = stride(from: 0, to: points.count, by: 4).map { index in
            ReaderPDFStrokeGeometry.bounds(of: [Array(points[index..<(index + 4)])]).intersection(mark.bounds)
        }.filter { !$0.isEmpty }
        return regions.isEmpty ? [mark.bounds] : regions
    }

    static func setMarkupReadOnly(_ readOnly: Bool, in annotation: PDFAnnotation) {
        let flag = 1 << 6
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        _ = annotation.setValue(NSNumber(value: readOnly ? flags | flag : flags & ~flag), forAnnotationKey: .flags)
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
        annotation.userName = style.author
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
                                         in page: CGRect) -> CGRect {
        let sideways = style.rotation % 180 != 0
        let available = sideways ? page.height : page.width
        let widthLimit = min(available, max(24, anchor.width))
        let font = style.fontName.flatMap { AnnotationFont(name: $0, size: style.size) }
            ?? .systemFont(ofSize: style.size)
        let size = styledTextSize(text, style: style, width: widthLimit)
        let lineHeight = (font.ascender + abs(font.descender) + font.leading).rounded(.up)
        let textHeight = min(sideways ? page.width : page.height,
                             max(24, max(size.height.rounded(.up), lineHeight) + 12))
        let width = sideways ? textHeight : widthLimit
        let height = sideways ? widthLimit : textHeight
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
