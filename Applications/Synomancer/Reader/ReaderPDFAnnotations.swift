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

enum ReaderPDFAnnotations {
    static let originalVersion = 1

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
                      ["Highlight", "Underline", "StrikeOut", "Text", "Ink", "Square", "Circle", "Line", "FreeText"].contains(type)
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
                  let page = copy.page(at: index), let annotation = self.annotation(for: mark) else { continue }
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
        case .highlight, .underline, .strikeOut:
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

    static func annotation(for mark: ReaderPDFMark) -> PDFAnnotation? {
        guard mark.hasValidGeometry else { return nil }
        let subtype: PDFAnnotationSubtype = switch mark.kind {
        case .highlight: .highlight
        case .underline: .underline
        case .strikeOut: .strikeOut
        case .note: .text
        case .ink, .signature, .squiggly: .ink
        case .rectangle: .square
        case .ellipse: .circle
        case .arrow: .line
        case .textBox: .freeText
        }
        let annotation = PDFAnnotation(bounds: mark.bounds, forType: subtype, withProperties: nil)
        annotation.shouldPrint = true
        annotation.userName = "Synomancer"
        _ = annotation.setValue(mark.id, forAnnotationKey: .name)
        let strokeColor: AnnotationColor = switch mark.color {
        case .black: .black
        case .blue: .systemBlue
        case .red: .systemRed
        case .green: .systemGreen
        case nil: mark.kind == .highlight ? .yellow : .systemOrange
        }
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
            annotation.border = border(width: mark.kind == .signature ? 1.8 : 2.2)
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
        case .squiggly:
            // PDFKit can save and redraw an ink path for a wavy underline.
            let width = mark.bounds.width
            let height = mark.bounds.height
            let stroke = min(1.2, min(width, height) / 4)
            let amplitude = min(1.2, height / 5)
            let baseline = stroke / 2 + amplitude
            let waves = max(1, Int(min(256, width / 4).rounded()))
            let steps = waves * 4
            let path = AnnotationPath()
            path.move(to: CGPoint(x: stroke / 2, y: baseline))
            for step in 1...steps {
                let phase = CGFloat(step) * .pi / 2
                let point = CGPoint(x: stroke / 2 + (width - stroke) * CGFloat(step) / CGFloat(steps),
                                    y: baseline + amplitude * sin(phase))
                #if os(macOS)
                path.line(to: point)
                #else
                path.addLine(to: point)
                #endif
            }
            annotation.border = border(width: stroke)
            annotation.add(path)
        case .arrow:
            guard let endpoints = mark.paths?.first else { return nil }
            annotation.border = border(width: 2)
            annotation.startPoint = local(endpoints[0], in: mark.bounds)
            annotation.endPoint = local(endpoints[1], in: mark.bounds)
            annotation.endLineStyle = .openArrow
        case .highlight, .underline, .strikeOut:
            let points = mark.quadrilateralPoints?.map { local($0, in: mark.bounds) } ?? [
                CGPoint(x: 0, y: mark.bounds.height),
                CGPoint(x: mark.bounds.width, y: mark.bounds.height),
                .zero,
                CGPoint(x: mark.bounds.width, y: 0)
            ]
            annotation.quadrilateralPoints = points.map { value(for: $0) }
        case .note:
            break
        }
        if let style = mark.nativeStyle { apply(style, to: annotation, mark: mark, strokeColor: strokeColor) }
        return annotation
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

    private static func components(_ color: AnnotationColor) -> ReaderPDFAnnotationStyle.Color? {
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
