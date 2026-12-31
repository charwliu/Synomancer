@_spi(PDFRendering) import PDFCore
import PDFRenderer
import struct PDFCatalogCore.PDFCatalogSource
import struct GraphicsCore.RasterCanvas
import class GraphicsCore.RasterPixels
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(macOS)
private typealias AnnotationPath = NSBezierPath
#else
private typealias AnnotationPath = UIBezierPath
#endif

private final class ReaderPDFCalloutAnnotation: PDFAnnotation {
    var legacyCallout: ReaderPDFCallout?
    var textBounds = CGRect.zero
}

private final class ReaderPDFStyledShape: PDFAnnotation {
    var shape: ReaderPDFMark.Kind = .rectangle
    var style = ReaderPDFShapeStyle()
}

private final class ReaderPDFVertexAnnotation: PDFAnnotation {
    var geometry: ReaderPDFVertexShape?
    var style = ReaderPDFShapeStyle()
}

private final class ReaderPDFStickyNote: PDFAnnotation {}

private final class ReaderPDFWavyUnderline: PDFAnnotation {
    var pageQuadrilaterals: [CGPoint] = []
}

extension ReaderPDFAnnotations {
    private static let squigglySubtype = PDFAnnotationSubtype(rawValue: "/Squiggly")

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
        if let annotation = annotation as? ReaderPDFCalloutAnnotation, let callout = annotation.legacyCallout {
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
        guard let pixels = annotationPreviewPixels(for: mark, on: page, authored: authored,
                                                   maximumSide: maximumSide) else { return nil }
        return try? PDFPlatformImage.make(pixels)
    }

    static func annotationPreviewPixels(for mark: ReaderPDFMark, on page: PDFPage, authored: AuthoredStamp?,
                                        maximumSide: Double = 1024) -> RasterPixels? {
        guard let annotation = annotation(for: mark, on: page, authoredStamp: authored),
              annotation.bounds.width > 0, annotation.bounds.height > 0,
              maximumSide.isFinite, (1...4096).contains(maximumSide),
              let crop = try? PDFGeometry.rect(annotation.bounds) else { return nil }
        PDFMetalDocument.installPageDrawing()
        let preview = page.rasterPreview(for: .cropBox, crop: crop, foreground: { [annotation] }, overlaysOnly: true)
        let size = preview.pageSize
        let scale = maximumSide / max(size.width, size.height)
        guard scale.isFinite, scale > 0 else { return nil }
        let width = Int(ceil(size.width * scale)), height = Int(ceil(size.height * scale))
        let frame = Rect2D(origin: Point2D(x: 0, y: 0), size: Size2D(width: Double(width), height: Double(height)))
        do {
            var canvas = try RasterCanvas(width: width, height: height)
            try preview.draw(into: &canvas, frame: frame, opaque: false)
            return try canvas.pixels()
        } catch { return nil }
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
            var dictionaries: PDFObjectRef?
            if let entry = page.pageRef?.dictionary { pdfRead(entry["Annots"]?.matching(.array), &dictionaries) }
            for (offset, annotation) in page.annotations.enumerated() {
                guard let name = annotation.value(forAnnotationKey: .name) as? String,
                      let id = ids[name], let type = annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                      PDFCatalogSource.snapshotSubtypes.contains(type)
                else { continue }
                // A provisional revision may be displayed before its library marks arrive.
                if type == "FreeText", annotation.value(forAnnotationKey: .defaultAppearance) == nil,
                   let dictionaries {
                    var entry: PDFObjectRef?
                    if pdfRead(dictionaries[offset]?.matching(.dictionary), &entry),
                       let appearance = legacyFreeTextAppearance(in: entry) {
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
        var dictionaries: PDFObjectRef?
        if let page = page.pageRef?.dictionary {
            pdfRead(page["Annots"]?.matching(.array), &dictionaries)
        }
        let replies = reviewReplies(on: page)
        return annotations.enumerated().compactMap { offset, annotation in
            guard replies.parents[offset] == nil else { return nil }
            var dictionary: PDFObjectRef?
            if let dictionaries { pdfRead(dictionaries[offset]?.matching(.dictionary), &dictionary) }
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

    static func reviewReplies(on page: PDFPage) -> (parents: [Int: Int], states: [Int: Review]) {
        page.pageRef?.reviewReplies() ?? ([:], [:])
    }

    private static func pdfDate(_ key: String, in entry: PDFObjectRef?) -> Date? {
        entry?.date(key)
    }

    struct AuthoredStamp {
        let annotation: PDFAnnotation
        let document: PDFDocument
        let mark: ReaderPDFMark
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

    static func originalStamps(in document: PDFDocument, scope: ReaderBookGeneration,
                               includeDrawings: Bool = false) -> [String: AuthoredStamp] {
        var result: [String: AuthoredStamp] = [:]
        let catalog = includeDrawings ? document.documentURL.flatMap { PDFCatalogSource(url: $0) } : nil
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), let array = page.pageRef?.dictionary["Annots"]?.matching(.array),
                  (0..<(array.count ?? 0)).contains(where: {
                      let type = array[$0]?["Subtype"]?.name
                      return type == "Stamp" || (includeDrawings && type == "Line")
                  }) else { continue }
            var imported: [String: ReaderPDFMark] = [:]
            if let catalog {
                try? catalog.forEachAnnotation(on: index + 1) { record, dictionary in
                    guard record.subtype == "Line", let mark = importedMark(record, in: dictionary, index: index, scope: scope)
                    else { return }
                    imported[mark.id] = mark
                }
            }
            for (annotation, mark) in originals(on: page, index: index, scope: scope) {
                guard annotation.importedAppearance != nil,
                      mark.kind == .stamp || (includeDrawings && mark.kind == .arrow) else { continue }
                result[mark.id] = AuthoredStamp(annotation: annotation, document: document, mark: imported[mark.id] ?? mark)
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
                    return !drawingsOnly || $0.mark.kind == .stamp || $0.mark.kind == .ink || $0.mark.kind == .signature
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

    private static func originalMark(_ annotation: PDFAnnotation, pageID: String, index: Int,
                                     origin: String, scope: ReaderBookGeneration, legacyInk: Bool,
                                     dictionary: PDFObjectRef?, recoversInkOutsideBounds: Bool) -> ReaderPDFMark? {
        // PDF annotation flags ReadOnly, Locked and LockedContents.
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        guard flags & 0x2C0 == 0, annotation.action == nil else { return nil }
        // Keep action-bearing originals on the page when replacing adopted marks.
        if let dictionary, dictionary["AA"] != nil
            || dictionary["A"] != nil { return nil }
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
        let signed = annotation.isHandwrittenSignature
        switch kind {
        case .highlight, .underline, .strikeOut, .squiggly:
            mark.quadrilateralPoints = annotation.quadrilateralPoints?.map { pagePoint(point(from: $0), in: bounds) }
        case .ink:
            if signed {
                mark.kind = .signature
            }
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
            let signature = name == "Signature" || signed
            setStamp(&mark, name: name, authoredText: authoredText, signature: signature,
                     color: components(annotation.color))
        default:
            break
        }
        let textBox = kind == .textBox
        // Interpret the recovered operators on a temporary object.
        // The source annotation and its appearance stream must stay untouched.
        let textSource: PDFAnnotation
        if textBox, annotation.value(forAnnotationKey: .defaultAppearance) == nil,
           let appearance = legacyFreeTextAppearance(in: dictionary) {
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

    static func usesNativeShape(_ mark: ReaderPDFMark) -> Bool {
        guard mark.kind == .arrow || mark.kind == .rectangle || mark.kind == .ellipse else { return false }
        // The original open scallop and freeform-cloud tools carry custom outlines.
        guard mark.vertexShape?.isFreeformCloud != true else { return false }
        guard mark.shapeStyle?.line == .scalloped else { return true }
        return mark.kind == .rectangle && mark.vertexShape == nil && mark.shapeStyle?.cloud != nil
    }

    static func annotation(for mark: ReaderPDFMark, on page: PDFPage? = nil,
                           forReading: Bool = false, authoredStamp: AuthoredStamp? = nil) -> PDFAnnotation? {
        guard mark.hasValidGeometry else { return nil }
        if let authoredStamp, let native = retainedDrawing(mark, from: authoredStamp) { return native }
        let inlineNote = mark.isInlineNote && page != nil
        let textStyle = mark.textStyle ?? ((inlineNote || mark.callout != nil) ? ReaderPDFTextStyle() : nil)
        let shapeStyle = mark.shapeStyle ?? (mark.kind == .arrow && mark.nativeOriginID == nil
            ? ReaderPDFShapeDrawing.style(for: mark, stroke: components(defaultColor(for: mark))) : nil)
        let nativeShape = usesNativeShape(mark)
        let nativePen = mark.kind == .ink && mark.penStyle != nil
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
        if mark.isStickyNote, forReading || mark.nativeOriginID == nil || mark.noteStyle != nil {
            annotation = ReaderPDFStickyNote(bounds: bounds, forType: subtype, withProperties: nil)
        } else if mark.kind == .squiggly {
            let underline = ReaderPDFWavyUnderline(bounds: bounds, forType: subtype, withProperties: nil)
            underline.pageQuadrilaterals = markupQuadrilaterals(for: mark)
            annotation = underline
        } else if let callout = mark.callout?.attached(to: mark.bounds) {
            let text = ReaderPDFCalloutAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
            text.legacyCallout = callout
            text.textBounds = mark.bounds
            annotation = text
        } else if let geometry = mark.vertexShape, !nativeShape {
            let shape = ReaderPDFVertexAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
            shape.geometry = geometry
            shape.style = shapeStyle ?? ReaderPDFShapeStyle()
            annotation = shape
        } else if let shapeStyle, !nativeShape {
            let shape = ReaderPDFStyledShape(bounds: bounds, forType: subtype, withProperties: nil)
            shape.shape = mark.kind
            shape.style = shapeStyle
            annotation = shape
        } else {
            annotation = PDFAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
        }
        if mark.signatureAppearance != nil {
            annotation.stampName = "Signature"
        } else if let stamp = mark.stamp {
            annotation.stampName = mark.nativeStampName ?? stamp.standard?.rawValue ?? "Custom"
            if mark.nativeStampSignature == true {
                guard annotation.setValue(NSNumber(value: 1), forAnnotationKey: PDFAnnotationKey(rawValue: "/ReaddleSignType")),
                      annotation.setValue(stamp.text, forAnnotationKey: PDFAnnotationKey(rawValue: "/ReaddleStampText"))
                else { return nil }
            }
        }
        // The native model keeps absolute, unrotated PDF geometry.
        do {
            if let callout = mark.callout?.attached(to: mark.bounds) {
                let ending: PDFLineStyle = switch callout.ending {
                case .none: .none
                case .openArrow: .openArrow
                case .closedArrow: .closedArrow
                }
                annotation.callout = try PDFCallout(textBounds: PDFGeometry.rect(mark.bounds),
                                                    tip: PDFGeometry.point(callout.tip),
                                                    knee: PDFGeometry.point(callout.knee),
                                                    anchor: PDFGeometry.point(callout.attachment), ending: ending)
            }
            if let shape = mark.vertexShape {
                annotation.vertices = try shape.points.map(PDFGeometry.point)
            }
            if mark.kind == .signature, let strokes = mark.paths {
                annotation.signature = .handwritten(try strokes.map { try $0.map(PDFGeometry.point) })
            }
        } catch { return nil }
        if mark.isHandwrittenSignature {
            guard annotation.setValue(NSNumber(value: 1), forAnnotationKey: PDFAnnotationKey(rawValue: "/SynoSignType")) else { return nil }
        }
        annotation.shouldPrint = true
        annotation.userName = mark.author ?? "Synomancer"
        annotation.modificationDate = mark.displayDate
        guard annotation.setValue(mark.id, forAnnotationKey: .name) else { return nil }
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
            // The handwritten setter has already populated relative InkList paths.
            if mark.kind == .signature { break }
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
            // PDFCore writes markup from its quads. Even a zero-width /BS
            // would request an unsupported border edit on a Squiggly.
            annotation.quadrilateralPoints = markupQuadrilaterals(for: mark).map { value(for: local($0, in: bounds)) }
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
            if nativeShape {
                annotation.opacity = Double(style.opacity * (style.stroke?.alpha ?? 1))
                if mark.kind != .arrow, mark.vertexShape?.closed != false {
                    if style.stroke == nil { annotation.color = .black }
                    let effect: PDFShapeStyle.BorderEffect = if style.line == .scalloped, let cloud = style.cloud {
                        .cloudy(intensity: Double(cloud.intensity))
                    } else { .solid }
                    let hatch = PDFAnnotationHatch(.init(rawValue: style.pattern.rawValue) ?? .none,
                                                  angle: style.patternRotation ?? 0)
                    annotation.shapeStyle = PDFShapeStyle(borderEffect: effect,
                        fillOpacity: Double(style.fill?.alpha ?? 1), hatch: hatch, strokeHidden: style.stroke == nil)
                }
            }
        }
        if let style = mark.penStyle {
            if nativePen {
                annotation.penStyle = PDFPenStyle(tip: style.variableWidth ? .fountain : .round, width: Double(style.width))
            }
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
            guard setMarkupReadOnly(true, in: annotation) else { return nil }
        }
        let needsAppearance = mark.stamp != nil || mark.signatureAppearance != nil || mark.isStickyNote
            || (mark.kind == .ink && !nativePen) || mark.kind == .signature || mark.kind == .squiggly
            || ((shapeStyle != nil || mark.vertexShape != nil) && !nativeShape) || mark.callout != nil
            || (subtype == .freeText && (textStyle != nil || (forReading && mark.nativeStyle?.lineWidth == 0)))
        if needsAppearance {
            let tint = mark.signatureColor.map { PDFInkColor(red: $0.red, green: $0.green, blue: $0.blue) }
            if mark.nativeStampName != nil, let original = authoredStamp?.annotation,
               let appearance = try? original.reusingStampAppearance(rotation: mark.stamp?.rotation ?? 0, tint: tint) {
                annotation.appearance = appearance
            } else {
                var artwork = mark
                if subtype == .freeText, mark.callout == nil {
                    artwork.bounds = bounds
                    if artwork.textStyle == nil {
                        let ink = annotation.fontColor.flatMap(components)
                        artwork.textStyle = .init(fontName: annotation.font?.fontName,
                                                  size: annotation.font?.pointSize ?? 12, foreground: ink)
                    }
                }
                annotation.appearance = try? rebuiltSnapshot(artwork, page: 1)?.standaloneAppearance()
            }
        }
        return annotation
    }

    private static func retainedDrawing(_ mark: ReaderPDFMark, from source: AuthoredStamp) -> PDFAnnotation? {
        guard mark.kind == source.mark.kind, mark.nativeOriginID == source.mark.nativeOriginID,
              let original = source.annotation.copy() as? PDFAnnotation else { return nil }
        if mark.kind == .stamp {
            let hadStringName = source.annotation.stampName.map { !$0.hasPrefix("/") } ?? false
            // Older library records used Draft for text-string /Name values.
            let matchingName = mark.nativeStampName == source.mark.nativeStampName
                || (hadStringName && mark.nativeStampName == "Draft")
            guard matchingName, mark.stamp?.image == source.mark.stamp?.image,
                  mark.signatureAppearance == source.mark.signatureAppearance else { return nil }
            let angle = source.annotation.rotation + (mark.stamp?.rotation ?? 0) - (source.mark.stamp?.rotation ?? 0)
            original.rotation = (angle % 360 + 360) % 360
            if original.isHandwrittenSignature, let tint = mark.signatureColor { original.color = platformColor(tint) }
        } else {
            guard let delta = translationPreservingAppearance(from: source.mark, to: mark),
                  let appearance = source.annotation.importedAppearance else { return nil }
            original.appearance = delta != .zero && source.annotation.needsArrowheadFillRepair
                ? .automatic : .imported(appearance)
        }
        original.bounds = mark.bounds
        original.contents = mark.contents.isEmpty ? nil : mark.contents
        original.userName = mark.author ?? mark.nativeStyle?.author
        original.modificationDate = mark.displayDate
        guard original.setValue(mark.id, forAnnotationKey: .name), (try? original.validate()) != nil else { return nil }
        return original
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

    static func applyStacking(_ ordered: [(ReaderPDFMark, PDFAnnotation)], on page: PDFPage) {
        let desired = ordered.sorted { ReaderPDFMark.stacksBefore($0.0, $1.0) }.map(\.1)
        let managed = Set(desired)
        guard page.annotations.filter({ managed.contains($0) }) != desired else { return }
        for annotation in desired { page.removeAnnotation(annotation) }
        for annotation in desired { page.addAnnotation(annotation) }
    }

    static func croppingImageStamp(_ mark: ReaderPDFMark, to crop: CGRect, on page: PDFPage) throws -> ReaderPDFMark {
        try croppingImageStamp(mark, to: PDFGeometry.rect(crop), pageRotation: page.rotation)
    }

    static func usesNoteIcon(_ annotation: PDFAnnotation) -> Bool {
        annotation is ReaderPDFStickyNote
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
                // Adjacent glyph advances can overlap a selection edge by rounding error.
                let inset = min(0.01, region.width / 4, region.height / 4)
                guard let selection = page.selection(for: region.insetBy(dx: inset, dy: inset)) else { return [] }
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

    @discardableResult
    static func setMarkupReadOnly(_ readOnly: Bool, in annotation: PDFAnnotation) -> Bool {
        let flag = 1 << 6
        let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        return annotation.setValue(NSNumber(value: readOnly ? flags | flag : flags & ~flag), forAnnotationKey: .flags)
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
        // A sticky note's border is part of its icon, not a shape border.
        if !mark.kind.isTextMarkup, annotation.type != "Text", let width = style.lineWidth {
            let nativeBorder = border(width: width)
            if let raw = style.borderStyle, let mode = PDFBorderStyle(rawValue: raw) { nativeBorder.style = mode }
            if mark.kind != .stamp || style.dashPattern?.isEmpty == false {
                nativeBorder.dashPattern = style.dashPattern?.map { NSNumber(value: Double($0)) }
            }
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
                                       dictionary: PDFObjectRef?) -> [[CGPoint]]? {
        // PDFKit converts /InkList to annotation-relative Beziers and can omit single-point strokes.
        // Use the raw page-space coordinates when the dictionary matches this annotation.
        return rawInkPaths(in: bounds, dictionary: dictionary) {
            guard let paths = annotation?.paths, !paths.isEmpty, paths.count <= 64 else { return nil }
            let strokes = paths.compactMap { inkPoints($0, in: bounds) }
            return strokes.count == paths.count ? strokes : nil
        }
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
