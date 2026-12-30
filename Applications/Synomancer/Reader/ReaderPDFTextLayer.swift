import CoreGraphics
import CoreText
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@_spi(PDFRendering) import PDFCore
import class PDFRenderer.PDFMetalDocument

struct ReaderPDFInsertedPages {
    private struct Name {
        let field: String
        let index: Int
        let bounds: CGRect
    }

    fileprivate struct Link: Equatable {
        let index: Int
        let bounds: CGRect
        let target: Int
        let view: String
    }

    private var fields: [Int: [Name]] = [:]
    fileprivate private(set) var links: [Int: [Link]] = [:]

    fileprivate var hasDestinationsToRestore: Bool { !links.isEmpty }

    fileprivate func destinationsPreserved(in document: PDFDocument) -> Bool {
        guard !links.isEmpty else { return true }
        let authored = ReaderPDFAuthoredDestinations(document)
        for (index, expected) in links {
            guard let page = document.page(at: index) else { return false }
            let actual = Self.authoredLinks(on: page, in: document, authored: authored, start: 0, includingFit: true)
            let byIndex = Dictionary(uniqueKeysWithValues: actual.map { ($0.index, $0) })
            guard expected.allSatisfy({ byIndex[$0.index] == $0 }) else { return false }
        }
        return true
    }

    init() {}

    init(document: PDFDocument, startingAt start: Int) {
        append(document: document, startingAt: start)
    }

    mutating func append(document: PDFDocument, startingAt start: Int) {
        let authored = ReaderPDFAuthoredDestinations(document)
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let annotations = page.annotations
            let names = annotations.enumerated().compactMap { ordinal, widget -> Name? in
                guard widget.type == "Widget", let field = widget.fieldName, !field.isEmpty else { return nil }
                return Name(field: field, index: ordinal, bounds: widget.bounds)
            }
            if !names.isEmpty { fields[start + index] = names }
            let destinations = Self.authoredLinks(on: page, in: document, authored: authored, start: start,
                                                  includingFit: true)
            if !destinations.isEmpty { links[start + index] = destinations }
        }
    }

    mutating func captureUnspecifiedLinks(in document: PDFDocument) throws {
        let authored = ReaderPDFAuthoredDestinations(document)
        for index in 0..<document.pageCount where links[index] == nil {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let destinations = Self.authoredLinks(on: page, in: document, authored: authored, start: 0,
                                                  includingFit: false)
            if !destinations.isEmpty { links[index] = destinations }
        }
    }

    func name(on page: Int, at index: Int, bounds: CGRect) -> String? {
        guard let candidates = fields[page] else { return nil }
        let matching = candidates.filter { $0.bounds.matches(bounds) }
        return matching.first { $0.index == index }?.field ?? (matching.count == 1 ? matching[0].field : nil)
    }

    private static func authoredLinks(on page: PDFPage, in document: PDFDocument,
                                      authored: ReaderPDFAuthoredDestinations, start: Int, includingFit: Bool) -> [Link] {
        let destinations = authored.links(on: page)
        guard destinations.contains(where: { $0.view.map { includingFit || $0.isUnspecifiedXYZ } == true }) else { return [] }
        return page.annotations.enumerated().compactMap { index, link in
            guard link.type == "Link", let target = link.destination?.page, target.document === document else { return nil }
            let targetIndex = document.index(for: target)
            guard (0..<document.pageCount).contains(targetIndex),
                  let view = ReaderPDFAuthoredDestinations.view(for: link, index: index, among: destinations),
                  (includingFit || view.isUnspecifiedXYZ), view.target == target.renderingPage?.dictionary else { return nil }
            return Link(index: index, bounds: link.bounds, target: start + targetIndex, view: view.parameters)
        }
    }
}

struct ReaderPDFAuthoredDestinations {
    enum Fit {
        case page(contentBounds: Bool)
        case width(top: CGFloat?, contentBounds: Bool)
        case height(left: CGFloat?, contentBounds: Bool)
        case rectangle(CGRect)
    }

    struct View {
        let target: CGPDFDictionaryRef
        let parameters: String
        let isUnspecifiedXYZ: Bool
        let fit: Fit?
    }

    fileprivate struct Link {
        let index: Int
        let bounds: CGRect
        let view: View?
    }

    private let source: CGPDFDocument?
    private let legacy: CGPDFDictionaryRef?
    private let names: [Data: CGPDFArrayRef]

    init(_ document: PDFDocument) {
        let source = document.renderingDocument
        self.source = source
        legacy = Self.dictionary(in: source?.catalog, key: "Dests")
        let catalogNames = Self.dictionary(in: source?.catalog, key: "Names")
        names = Self.readNameTree(Self.dictionary(in: catalogNames, key: "Dests"))
    }

    var outlineRoot: CGPDFDictionaryRef? { Self.dictionary(in: source?.catalog, key: "Outlines") }

    fileprivate func links(on page: PDFPage) -> [Link] {
        guard let source = page.renderingPage, let dictionary = source.dictionary else { return [] }
        return withExtendedLifetime(source) {
            var annotations: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { return [] }
            return (0..<CGPDFArrayGetCount(annotations)).compactMap { index in
                var item: CGPDFDictionaryRef?
                var subtype: UnsafePointer<CChar>?
                guard CGPDFArrayGetDictionary(annotations, index, &item), let item,
                      CGPDFDictionaryGetName(item, "Subtype", &subtype), let subtype,
                      String(cString: subtype) == "Link", let bounds = pdfAnnotationBounds(item) else { return nil }
                return Link(index: index, bounds: bounds, view: view(of: item))
            }
        }
    }

    fileprivate static func view(for annotation: PDFAnnotation, index: Int, among links: [Link]) -> View? {
        let matching = links.filter { $0.bounds.matches(annotation.bounds) }
        return (matching.first { $0.index == index } ?? (matching.count == 1 ? matching[0] : nil))?.view
    }

    func fit(for destination: PDFDestination, on sourcePage: PDFPage) -> Fit? {
        guard let target = destination.page, let document = target.document, sourcePage.document === document,
              let match = sourcePage.annotations.enumerated().first(where: {
                  $0.element.type == "Link" && $0.element.destination === destination
              }), let view = Self.view(for: match.element, index: match.offset, among: links(on: sourcePage)),
              view.target == target.renderingPage?.dictionary else { return nil }
        return view.fit
    }

    func fit(for outline: PDFOutline, to target: PDFPage) -> Fit? {
        view(for: outline, to: target)?.fit
    }

    func view(for outline: PDFOutline, to target: PDFPage) -> View? {
        guard let document = target.document, outline.document === document,
              let root = document.outlineRoot, var raw = outlineRoot else { return nil }
        var path: [PDFOutline] = []
        var current = outline
        while current !== root {
            guard path.count < 256, let parent = current.parent else { return nil }
            path.append(current)
            current = parent
        }
        return withExtendedLifetime(source) {
            var visited = Set<CGPDFDictionaryRef>()
            for entry in path.reversed() {
                guard let first = Self.dictionary(in: raw, key: "First"), visited.insert(first).inserted else { return nil }
                raw = first
                for _ in 0..<entry.index {
                    guard let next = Self.dictionary(in: raw, key: "Next"), visited.insert(next).inserted else { return nil }
                    raw = next
                }
                var title: CGPDFStringRef?
                guard CGPDFDictionaryGetString(raw, "Title", &title), let title,
                      let label = CGPDFStringCopyTextString(title), label as String == entry.label else { return nil }
            }
            guard let view = view(of: raw), view.target == target.renderingPage?.dictionary else { return nil }
            return view
        }
    }

    private static func dictionary(in parent: CGPDFDictionaryRef?, key: String) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        guard let parent, CGPDFDictionaryGetDictionary(parent, key, &value) else { return nil }
        return value
    }

    func view(of item: CGPDFDictionaryRef) -> View? {
        var entry: CGPDFObjectRef?
        if !CGPDFDictionaryGetObject(item, "Dest", &entry) {
            var type: UnsafePointer<CChar>?
            guard let action = Self.dictionary(in: item, key: "A"),
                  CGPDFDictionaryGetName(action, "S", &type), let type, String(cString: type) == "GoTo",
                  CGPDFDictionaryGetObject(action, "D", &entry) else { return nil }
        }
        guard let entry else { return nil }
        return withExtendedLifetime(source) {
            guard let destination = resolve(entry) else { return nil }
            return Self.preservedView(destination)
        }
    }

    private func resolve(_ entry: CGPDFObjectRef) -> CGPDFArrayRef? {
        switch CGPDFObjectGetType(entry) {
        case .name:
            var name: UnsafePointer<CChar>?
            var value: CGPDFObjectRef?
            guard let legacy, CGPDFObjectGetValue(entry, .name, &name), let name,
                  CGPDFDictionaryGetObject(legacy, name, &value), let value else { return nil }
            return Self.array(from: value)
        case .string:
            var name: CGPDFStringRef?
            guard CGPDFObjectGetValue(entry, .string, &name), let name, let key = Self.key(name) else { return nil }
            return names[key]
        default: return Self.array(from: entry)
        }
    }

    private static func array(from entry: CGPDFObjectRef) -> CGPDFArrayRef? {
        var array: CGPDFArrayRef?
        if CGPDFObjectGetValue(entry, .array, &array) { return array }
        var wrapper: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(entry, .dictionary, &wrapper), let wrapper,
              CGPDFDictionaryGetArray(wrapper, "D", &array) else { return nil }
        return array
    }

    private static func key(_ name: CGPDFStringRef) -> Data? {
        CGPDFStringGetBytePtr(name).map { Data(bytes: $0, count: CGPDFStringGetLength(name)) }
    }

    private static func readNameTree(_ root: CGPDFDictionaryRef?) -> [Data: CGPDFArrayRef] {
        guard let root else { return [:] }
        var result: [Data: CGPDFArrayRef] = [:]
        var visited: Set<CGPDFDictionaryRef> = [root]
        var ambiguous = Set<Data>()
        var work = [root]
        while let node = work.popLast(), !Task.isCancelled {
            var children: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(node, "Kids", &children), let children {
                for index in 0..<CGPDFArrayGetCount(children) {
                    var child: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(children, index, &child), let child, visited.insert(child).inserted {
                        work.append(child)
                    }
                }
            }
            var entries: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(node, "Names", &entries), let entries else { continue }
            for index in stride(from: 0, to: CGPDFArrayGetCount(entries) - 1, by: 2) {
                var name: CGPDFStringRef?
                var value: CGPDFObjectRef?
                guard CGPDFArrayGetString(entries, index, &name), let name, let key = key(name),
                      CGPDFArrayGetObject(entries, index + 1, &value), let value, let destination = array(from: value),
                      !ambiguous.contains(key) else { continue }
                if result.updateValue(destination, forKey: key) != nil {
                    result.removeValue(forKey: key)
                    ambiguous.insert(key)
                }
            }
        }
        return result
    }

    private static func preservedView(_ destination: CGPDFArrayRef) -> View? {
        var target: CGPDFDictionaryRef?
        var name: UnsafePointer<CChar>?
        guard CGPDFArrayGetDictionary(destination, 0, &target), let target,
              CGPDFArrayGetName(destination, 1, &name), let name else { return nil }
        let mode = String(cString: name)
        let count: Int
        switch mode {
        case "Fit", "FitB": count = 0
        case "FitH", "FitBH", "FitV", "FitBV": count = 1
        case "FitR": count = 4
        case "XYZ": count = 3
        default: return nil
        }
        guard CGPDFArrayGetCount(destination) == count + 2 else { return nil }
        var result = "/" + mode
        var unspecified = false
        var coordinates: [CGFloat] = []
        for index in 2..<(2 + count) {
            var value: CGFloat = 0
            if CGPDFArrayGetNumber(destination, index, &value), value.isFinite {
                if mode != "XYZ" { coordinates.append(value) }
                if mode == "XYZ", index == 4, value == 0 { unspecified = true }
                result += " " + String(format: "%.16f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
            } else {
                var value: CGPDFObjectRef?
                guard count == 1 || mode == "XYZ", CGPDFArrayGetObject(destination, index, &value), let value,
                      CGPDFObjectGetType(value) == .null else { return nil }
                unspecified = true
                result += " null"
            }
        }
        if mode == "XYZ", !unspecified { return nil }
        let fit: Fit? = switch mode {
        case "Fit", "FitB": .page(contentBounds: mode == "FitB")
        case "FitH", "FitBH": .width(top: coordinates.first, contentBounds: mode == "FitBH")
        case "FitV", "FitBV": .height(left: coordinates.first, contentBounds: mode == "FitBV")
        case "FitR" where coordinates.count == 4 && coordinates[0] < coordinates[2] && coordinates[1] < coordinates[3]:
            .rectangle(CGRect(x: coordinates[0], y: coordinates[1],
                              width: coordinates[2] - coordinates[0], height: coordinates[3] - coordinates[1]))
        default: nil
        }
        return View(target: target, parameters: result, isUnspecifiedXYZ: mode == "XYZ", fit: fit)
    }

    static func markedBounds(on page: PDFPage, in box: CGRect) -> CGRect? {
        guard let pageRef = page.renderingPage, !box.isEmpty, !box.isInfinite,
              box.width.isFinite, box.height.isFinite else { return nil }
        // Draw onto transparency so white marks count and the sheet's unpainted background does not.
        let scale = 1024 / max(box.width, box.height)
        guard scale.isFinite, scale > 0 else { return nil }
        let width = max(1, Int(ceil(box.width * scale)))
        let height = max(1, Int(ceil(box.height * scale)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let buffer = context.data else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.clip(to: box)
        do {
            try PDFMetalDocument.drawBody(pageRef, in: context, opaque: false)
        } catch {
            return nil
        }
        let pixels = buffer.assumingMemoryBound(to: UInt8.self)
        var minX = width
        var maxX = -1
        var minRow = height
        var maxRow = -1
        for y in 0..<height {
            let row = pixels.advanced(by: y * context.bytesPerRow)
            for x in 0..<width where row[4 * x + 3] != 0 {
                minX = min(minX, x)
                maxX = max(maxX, x)
                minRow = min(minRow, y)
                maxRow = max(maxRow, y)
            }
        }
        guard minX <= maxX else { return nil }
        // Bitmap rows run downwards, while unrotated PDF page coordinates run upwards.
        return CGRect(x: box.minX + CGFloat(minX) / scale, y: box.minY + CGFloat(height - 1 - maxRow) / scale,
                      width: CGFloat(maxX + 1 - minX) / scale, height: CGFloat(maxRow + 1 - minRow) / scale)
            .intersection(box)
    }
}

struct ReaderPDFOriginalNotes {
    let file: URL
    let pages: [String]
    let scope: ReaderBookGeneration
    var editedStyles: [String: ReaderPDFNoteStyle] = [:]
    var editedBounds: [String: CGRect] = [:]
}

enum ReaderPDFExportData {
    static func isolatingForms(in incoming: PDFDocument, from destination: PDFDocument) throws -> PDFDocument {
        try isolatingForms(in: incoming, avoiding: formRoots(in: destination))
    }

    static func formRoots(in document: PDFDocument) -> Set<String> {
        var names = Set<String>()
        for index in 0..<document.pageCount {
            for widget in document.page(at: index)?.annotations ?? [] where widget.type == "Widget" {
                if let name = widget.fieldName, let root = name.split(separator: ".").first {
                    names.insert(String(root))
                }
            }
        }
        return names
    }

    static func isolatingForms(in incoming: PDFDocument, avoiding existing: Set<String>) throws -> PDFDocument {
        let inserted = formRoots(in: incoming)
        guard !existing.isDisjoint(with: inserted) else { return incoming }
        let bytes = try representation(of: incoming, formSource: incoming.documentURL)
        var result = try IncrementalPDF(source: bytes)
        try result.renameFormRoots(avoiding: existing.union(inserted))
        guard let isolated = PDFDocument(data: try result.finish()) else { throw ReaderFailure.unsupportedPDFEdit }
        return isolated
    }

    static func writeSnapshot(of document: PDFDocument, to url: URL, formSource: URL? = nil,
                              insertedPages: ReaderPDFInsertedPages? = nil) throws {
        let forms = try captureButtons(in: document, source: formSource)
        let labels = try PDFPageLabels.ranges(pageCount: document.pageCount) { document.page(at: $0)?.renderingPage }
        var navigation = insertedPages ?? ReaderPDFInsertedPages()
        try navigation.captureUnspecifiedLinks(in: document)
        if !forms.hasWidgets && labels.isEmpty && !navigation.hasDestinationsToRestore
            && !hasSquigglyAnnotations(in: document) && !hasNamedStamps(in: document)
            && !needsAnnotationRepair(in: document) {
            guard document.write(to: url) else { throw ReaderFailure.unsupportedPDFEdit }
        } else {
            let data = try representation(of: document, restoring: forms, labels: labels, insertedPages: navigation)
            try data.write(to: url, options: .atomic)
        }
    }

    static func representation(of document: PDFDocument, options: [PDFDocumentWriteOption: Any] = [:],
                               formSource: URL? = nil, insertedPages: ReaderPDFInsertedPages? = nil,
                               originalNotes: ReaderPDFOriginalNotes? = nil,
                               reviews: [Int: [String: ReaderPDFAnnotations.Review]] = [:]) throws -> Data {
        let labels = try PDFPageLabels.ranges(pageCount: document.pageCount) { document.page(at: $0)?.renderingPage }
        if options[.burnInAnnotationsOption] as? Bool == true {
            guard let bytes = document.dataRepresentation(options: options) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let pdf = CGDataProvider(data: bytes as CFData).flatMap { CGPDFDocument($0) }
            let hasForm = withExtendedLifetime(pdf) {
                pdf?.catalog.map { CGPDFDictionaryGetDictionary($0, "AcroForm", nil) } ?? false
            }
            guard hasForm || !labels.isEmpty else { return bytes }
            var output = try IncrementalPDF(source: bytes)
            if hasForm { try output.removeFlattenedForm() }
            try output.restorePageLabels(labels)
            return try output.finish()
        }
        var navigation = insertedPages ?? ReaderPDFInsertedPages()
        try navigation.captureUnspecifiedLinks(in: document)
        var bytes = try representation(of: document, restoring: captureButtons(in: document, source: formSource),
                                       labels: labels, options: options, insertedPages: navigation)
        if let originalNotes { bytes = try restoreNoteAppearances(in: bytes, source: originalNotes) }
        guard !reviews.isEmpty else { return bytes }
        return try writingAnnotationReviews(reviews, in: bytes, from: document)
    }

    private static func writingAnnotationReviews(_ reviews: [Int: [String: ReaderPDFAnnotations.Review]],
                                                  in bytes: Data, from source: PDFDocument) throws -> Data {
        guard let written = PDFDocument(data: bytes), written.pageCount == source.pageCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var output = try IncrementalPDF(source: bytes)
        let pages = try output.pages()
        guard pages.count == written.pageCount else { throw ReaderFailure.unsupportedPDFEdit }
        for (index, states) in reviews.sorted(by: { $0.key < $1.key }) {
            guard pages.indices.contains(index), let original = source.page(at: index), let saved = written.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let annotations = saved.annotations
            var positions: [Int: ReaderPDFAnnotations.Review] = [:]
            for annotation in original.annotations {
                guard let id = annotation.value(forAnnotationKey: .name) as? String, let state = states[id] else { continue }
                let match = annotations.indices.first {
                    annotations[$0].value(forAnnotationKey: .name) as? String == id
                }
                let candidates = match.map { [$0] } ?? annotations.indices.filter {
                    annotations[$0].value(forAnnotationKey: .name) == nil && annotations[$0].type == annotation.type
                        && annotations[$0].bounds.matches(annotation.bounds) && annotations[$0].contents == annotation.contents
                }
                guard candidates.count == 1, let position = candidates.first,
                      positions.updateValue(state, forKey: position) == nil else { throw ReaderFailure.unsupportedPDFEdit }
            }
            guard positions.count == states.count else { throw ReaderFailure.unsupportedPDFEdit }
            let existing = ReaderPDFAnnotations.reviewReplies(on: saved).parents
            let replaced = Set(existing.compactMap { positions[$0.value] == nil ? nil : $0.key })
            try output.writeAnnotationReviews(positions, replacing: replaced, on: pages[index], annotationCount: annotations.count)
        }
        try output.requireReviewAnnotationVersion()
        return try output.finish()
    }

    private static func representation(of document: PDFDocument, restoring forms: PDFButtonAppearances,
                                       labels: [PDFPageLabels.LabelRange],
                                       options: [PDFDocumentWriteOption: Any] = [:],
                                       insertedPages: ReaderPDFInsertedPages) throws -> Data {
        let calculation = forms.hasWidgets ? ReaderPDFEditing.formCalculation(in: document) : nil
        guard var bytes = document.dataRepresentation(options: options) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        bytes = try restoringAnnotationProperties(in: bytes, from: document)
        guard forms.hasWidgets || !labels.isEmpty || insertedPages.hasDestinationsToRestore else { return bytes }
        // PDFCore can preserve the original label tree and destination parameters,
        // even in documents with xref streams that the classic repair writer cannot edit.
        if !forms.hasWidgets, let saved = PDFDocument(data: bytes), saved.pageCount == document.pageCount,
           let written = try? PDFPageLabels.ranges(pageCount: saved.pageCount, pageAt: { saved.page(at: $0)?.renderingPage }),
           written.elementsEqual(labels, by: { $0.index == $1.index && $0.rule == $1.rule }),
           insertedPages.destinationsPreserved(in: saved) {
            return bytes
        }
        var output = try IncrementalPDF(source: bytes)
        if forms.hasWidgets {
            var links = try output.connectFormWidgets(insertedPages: insertedPages)
            if links.registeredFields {
                // Resolve the repaired fields and their parent references before restoring button appearances.
                bytes = try output.finish()
                output = try IncrementalPDF(source: bytes)
                links = try output.connectFormWidgets()
                guard !links.registeredFields else { throw ReaderFailure.unsupportedPDFEdit }
            }
            _ = try output.restoreButtons(forms, canonicalWidgets: links.replacements)
        }
        if !insertedPages.links.isEmpty { try output.restorePageLinks(insertedPages.links) }
        try output.restorePageLabels(labels)
        let result = output.hasChanges ? try output.finish() : bytes
        if let calculation {
            guard let reopened = PDFDocument(data: result), ReaderPDFEditing.formCalculation(in: reopened) == calculation else {
                throw ReaderFailure.unsupportedPDFEdit
            }
        }
        return result
    }

    private static func hasSquigglyAnnotations(in document: PDFDocument) -> Bool {
        (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains { $0.type == "Squiggly" } == true
        }
    }

    static func restoringAnnotationProperties(in bytes: Data, from source: PDFDocument) throws -> Data {
        let bytes = try restoringMarkupGeometry(in: bytes, from: source)
        let named = try restoringStampNames(in: bytes, from: source)
        guard needsAnnotationRepair(in: source) else { return named }
        guard let written = PDFDocument(data: named), written.pageCount == source.pageCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var changes: [Int: [Int: [String: String]]] = [:]
        for index in 0..<source.pageCount {
            let saved = written.page(at: index)?.annotations ?? []
            for annotation in source.page(at: index)?.annotations ?? [] {
                guard let fields = ReaderPDFAnnotations.geometryProperties(for: annotation) else { continue }
                let id = annotation.value(forAnnotationKey: .name) as? String
                let expectedType = annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let matches = saved.indices.filter {
                    saved[$0].bounds.matches(annotation.bounds) && saved[$0].contents == annotation.contents && changes[index]?[$0] == nil
                }
                let typed = matches.filter { saved[$0].type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == expectedType }
                let match = id.flatMap { id in matches.first { saved[$0].value(forAnnotationKey: .name) as? String == id } }
                    ?? (typed.count == 1 ? typed.first : nil) ?? (matches.count == 1 ? matches.first : nil)
                guard let match else { throw ReaderFailure.unsupportedPDFEdit }
                var properties = fields
                // PDFKit can omit the annotation name even when the appearance survives serialization.
                if let id, id.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45 }) {
                    properties["NM"] = "(\(id))"
                }
                changes[index, default: [:]][match] = properties
            }
            // Merge the saved style with CL/RD in one rewrite, preserving edits.
            guard let page = written.page(at: index)?.renderingPage?.dictionary else { continue }
            var array: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(page, "Annots", &array), let array else { continue }
            for position in 0..<CGPDFArrayGetCount(array) {
                var entry: CGPDFDictionaryRef?
                var subtype: UnsafePointer<CChar>?
                guard CGPDFArrayGetDictionary(array, position, &entry), let entry,
                      CGPDFDictionaryGetName(entry, "Subtype", &subtype), let subtype,
                      String(cString: subtype) == "FreeText",
                      let appearance = ReaderPDFAnnotations.legacyFreeTextAppearance(in: entry) else { continue }
                let hex = appearance.utf8.map { String(format: "%02X", $0) }.joined()
                changes[index, default: [:]][position, default: [:]]["DA"] = "<\(hex)>"
            }
        }
        guard !changes.isEmpty else { return named }
        var output = try IncrementalPDF(source: named)
        try output.restoreAnnotationGeometry(changes)
        return try output.finish()
    }

    private static func needsAnnotationRepair(in document: PDFDocument) -> Bool {
        (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains {
                $0.type == "FreeText" || ReaderPDFAnnotations.geometryProperties(for: $0) != nil
            } == true
        }
    }

    private static func restoringMarkupGeometry(in bytes: Data, from source: PDFDocument) throws -> Data {
        guard hasSquigglyAnnotations(in: source) else { return bytes }
        // PDFKit can omit the required geometry and emit a PDF 1.3 header for this PDF 1.4 subtype.
        var versionedBytes = bytes
        let header = Data("%PDF-1.".utf8)
        if bytes.starts(with: header), bytes.count > header.count,
           (48...51).contains(bytes[bytes.startIndex + header.count]) {
            versionedBytes[versionedBytes.startIndex + header.count] = 52
        }
        guard let written = PDFDocument(data: bytes), written.pageCount == source.pageCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var changes: [Int: [Int: [CGPoint]]] = [:]
        for index in 0..<source.pageCount {
            let original = source.page(at: index)?.annotations.filter { $0.type == "Squiggly" } ?? []
            guard !original.isEmpty else { continue }
            let saved = written.page(at: index)?.annotations.enumerated().filter { $0.element.type == "Squiggly" } ?? []
            guard original.count == saved.count else { throw ReaderFailure.unsupportedPDFEdit }
            var unmatched = saved
            for annotation in original {
                guard let match = unmatched.firstIndex(where: {
                    $0.element.bounds.matches(annotation.bounds) && $0.element.contents == annotation.contents
                }) else { throw ReaderFailure.unsupportedPDFEdit }
                let entry = unmatched.remove(at: match)
                let points = ReaderPDFAnnotations.squigglyQuadrilaterals(annotation)
                if !points.isEmpty, points != ReaderPDFAnnotations.squigglyQuadrilaterals(entry.element) {
                    changes[index, default: [:]][entry.offset] = points
                }
            }
        }
        guard !changes.isEmpty else { return versionedBytes }
        var output = try IncrementalPDF(source: versionedBytes)
        try output.restoreSquigglyQuadrilaterals(changes)
        return try output.finish()
    }

    private static func stampName(_ annotation: PDFAnnotation) -> String? {
        guard annotation.type == "Stamp",
              let name = annotation.stampName?.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
              !name.isEmpty, name.utf8.count <= 127,
              name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { return nil }
        return name
    }

    private static func hasNamedStamps(in document: PDFDocument) -> Bool {
        (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains { stampName($0) != nil } == true
        }
    }

    private static func restoringStampNames(in bytes: Data, from source: PDFDocument) throws -> Data {
        guard hasNamedStamps(in: source) else { return bytes }
        guard let written = PDFDocument(data: bytes), written.pageCount == source.pageCount
        else { throw ReaderFailure.unsupportedPDFEdit }
        var changes: [Int: [Int: String]] = [:]
        for index in 0..<source.pageCount {
            var saved = written.page(at: index)?.annotations.enumerated().filter { $0.element.type == "Stamp" } ?? []
            for annotation in source.page(at: index)?.annotations ?? [] {
                guard let name = stampName(annotation) else { continue }
                let id = annotation.value(forAnnotationKey: .name) as? String
                let match = id.flatMap { id in saved.firstIndex { $0.element.value(forAnnotationKey: .name) as? String == id } }
                    ?? saved.firstIndex { $0.element.bounds.matches(annotation.bounds) && $0.element.contents == annotation.contents }
                guard let match else { continue }
                let entry = saved.remove(at: match)
                if name != stampName(entry.element) { changes[index, default: [:]][entry.offset] = name }
            }
        }
        guard !changes.isEmpty else { return bytes }
        // On pages loaded from a PDF, PDFKit can serialize a custom stamp's name as /Draft.
        var output = try IncrementalPDF(source: bytes)
        try output.restoreStampNames(changes)
        return try output.finish()
    }

    private static let noteAppearanceKeys: Set<String> = [
        "Rect", "AP", "AS", "Name", "C", "CA", "BM", "Border", "BS", "Rotate", "QuadPoints"
    ]

    private static func restoreNoteAppearances(in bytes: Data, source: ReaderPDFOriginalNotes) throws -> Data {
        guard let exported = PDFDocument(data: bytes), let original = PDFDocument(url: source.file),
              exported.pageCount == source.pages.count else { return bytes }
        var replacements: [Int: [Int: [String: PDFAppearanceValue]]] = [:]
        var capture = PDFAppearanceCapture()
        for (index, pageID) in source.pages.enumerated() {
            try Task.checkCancellation()
            guard let page = exported.page(at: index),
                  let originalIndex = ReaderPDFAnchor.originalIndex(of: pageID),
                  let sourcePage = original.page(at: originalIndex) else { continue }
            let live = page.annotations.enumerated().filter { $0.element.type == "Text" }
            guard !live.isEmpty, let dictionary = sourcePage.renderingPage?.dictionary else { continue }
            var annotations: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dictionary, "Annots", &annotations), let annotations else { continue }
            let sourceAnnotations = sourcePage.annotations
            for (annotation, mark) in ReaderPDFAnnotations.originals(on: sourcePage, index: originalIndex, scope: source.scope)
                where mark.kind == .note {
                if let edit = source.editedStyles[mark.id], edit.color != mark.nativeStyle?.color { continue }
                let matches = live.filter { $0.element.value(forAnnotationKey: .name) as? String == mark.id }
                guard matches.count == 1, let destination = matches.first,
                      let position = sourceAnnotations.firstIndex(where: { $0 === annotation }),
                      position < CGPDFArrayGetCount(annotations) else { continue }
                var record: CGPDFDictionaryRef?
                var subtype: UnsafePointer<CChar>?
                var contents: CGPDFStringRef?
                guard CGPDFArrayGetDictionary(annotations, position, &record), let record,
                      CGPDFDictionaryGetName(record, "Subtype", &subtype), let subtype, String(cString: subtype) == "Text",
                      let bounds = pdfAnnotationBounds(record),
                      abs(bounds.minX - mark.bounds.minX) < 0.002, abs(bounds.maxY - mark.bounds.maxY) < 0.002 else { continue }
                CGPDFDictionaryGetString(record, "Contents", &contents)
                let text = contents.flatMap(CGPDFStringCopyTextString).map { $0 as String } ?? ""
                guard text == mark.contents else { continue }
                var appearance = try capture.fields(record, keeping: noteAppearanceKeys)
                if let moved = source.editedBounds[mark.id], moved != mark.bounds {
                    let offset = CGPoint(x: moved.minX - mark.bounds.minX, y: moved.maxY - mark.bounds.maxY)
                    let position = bounds.offsetBy(dx: offset.x, dy: offset.y)
                    let coordinates = [position.minX, position.minY, position.maxX, position.maxY]
                    appearance["Rect"] = .array(coordinates.map { value in
                        .raw(Data(String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(value)).utf8))
                    })
                }
                replacements[index, default: [:]][destination.offset] = appearance
            }
        }
        guard !replacements.isEmpty else { return bytes }
        var output = try IncrementalPDF(source: bytes)
        try output.restoreNoteAppearances(replacements, replacing: noteAppearanceKeys, resources: capture.resources)
        return output.hasChanges ? try output.finish() : bytes
    }

    private static func captureButtons(in document: PDFDocument, source: URL?) throws -> PDFButtonAppearances {
        var capture = PDFAppearanceCapture()
        // The live reader can export repeatedly. Read the authored appearances from the
        // current revision on disk because PDFKit mutates the live ones when it writes.
        let formSource = source.flatMap { CGPDFDocument($0 as CFURL) }
        var hasWidgets = false
        let buttons = try (0..<document.pageCount).flatMap { index -> [PDFButtonAppearance] in
            guard let page = document.page(at: index) else { return [] }
            let annotations = page.annotations
            if annotations.contains(where: { $0.type == "Widget" }) { hasWidgets = true }
            guard let source = formSource?.page(at: index + 1) ?? page.renderingPage,
                  let pageDictionary = source.dictionary else { return [] }
            var originals: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(pageDictionary, "Annots", &originals), let originals else { return [] }
            let candidates = (0..<CGPDFArrayGetCount(originals)).compactMap { position -> PDFButtonAppearance.Source? in
                var annotation: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(originals, position, &annotation), let annotation else { return nil }
                return PDFButtonAppearance.Source(annotation: annotation, position: position)
            }
            var used = Set<Int>()
            return try annotations.enumerated().compactMap { position, button in
                guard button.widgetFieldType == .button,
                      button.widgetControlType == .radioButtonControl || button.widgetControlType == .checkBoxControl,
                      button.buttonWidgetState == .onState || button.buttonWidgetState == .offState else { return nil }
                let matches = candidates.filter { !used.contains($0.position) && $0.bounds.matches(button.bounds) }
                let preferred = matches.filter { $0.name == button.buttonWidgetStateString }
                let original = preferred.count == 1 ? preferred.first
                    : matches.first { $0.position == position } ?? (matches.count == 1 ? matches.first : nil)
                guard let original else { return nil }
                used.insert(original.position)
                let appearance = try withExtendedLifetime(source) { try capture.appearance(original.appearance) }
                return PDFButtonAppearance(page: index, position: position, bounds: original.bounds,
                                           name: original.name, appearance: appearance,
                                           isOn: button.buttonWidgetState == .onState)
            }
        }
        return PDFButtonAppearances(hasWidgets: hasWidgets, buttons: buttons, resources: capture.resources)
    }

    static func restoringAnnotationNames(in bytes: Data, names: [Int: [Int: String]]) throws -> Data {
        var document = try IncrementalPDF(source: bytes)
        try document.restoreAnnotationNames(names)
        return try document.finish()
    }

    static func normalized(_ source: Data) -> Data {
        guard source.count <= 256 * 1024 * 1024, var document = try? IncrementalPDF(source: source) else {
            return source
        }
        document.normalizePDFKitAnnotations()
        return (try? document.finish()) ?? source
    }
}

// Quartz preserves the source appearance dictionaries until a button's value is changed.
// At that point it writes one drawing and loses the alternate choices for the next reader.
private struct PDFButtonAppearance {
    struct Source {
        let position: Int
        let bounds: CGRect
        let name: String
        let appearance: CGPDFDictionaryRef

        init?(annotation: CGPDFDictionaryRef, position: Int) {
            var subtype: UnsafePointer<CChar>?
            var appearance: CGPDFDictionaryRef?
            var normal: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetName(annotation, "Subtype", &subtype), let subtype, String(cString: subtype) == "Widget",
                  CGPDFDictionaryGetDictionary(annotation, "AP", &appearance), let appearance,
                  CGPDFDictionaryGetDictionary(appearance, "N", &normal), let normal,
                  let bounds = pdfAnnotationBounds(annotation) else { return nil }
            var names: [String] = []
            CGPDFDictionaryApplyBlock(normal, { name, value, _ in
                var stream: CGPDFStreamRef?
                let name = pdfName(name)
                if name != "Off", CGPDFObjectGetValue(value, .stream, &stream) { names.append(name) }
                return true
            }, nil)
            guard names.count == 1, let name = names.first else { return nil }
            self.name = name
            self.position = position
            self.appearance = appearance
            self.bounds = bounds
        }
    }

    let page: Int
    let position: Int
    let bounds: CGRect
    let name: String
    let appearance: PDFAppearanceValue
    let isOn: Bool

    var state: String { isOn ? name : "Off" }
}

private struct PDFButtonAppearances {
    let hasWidgets: Bool
    let buttons: [PDFButtonAppearance]
    let resources: [PDFAppearanceResource]
}

private extension CGRect {
    func matches(_ other: CGRect) -> Bool {
        abs(minX - other.minX) < 0.002 && abs(minY - other.minY) < 0.002
            && abs(maxX - other.maxX) < 0.002 && abs(maxY - other.maxY) < 0.002
    }
}

private func pdfAnnotationBounds(_ annotation: CGPDFDictionaryRef) -> CGRect? {
    var rect: CGPDFArrayRef?
    guard CGPDFDictionaryGetArray(annotation, "Rect", &rect), let rect, CGPDFArrayGetCount(rect) == 4 else { return nil }
    var coordinates = [CGFloat](repeating: 0, count: 4)
    for index in coordinates.indices {
        guard CGPDFArrayGetNumber(rect, index, &coordinates[index]), coordinates[index].isFinite else { return nil }
    }
    return CGRect(x: coordinates[0], y: coordinates[1],
                  width: coordinates[2] - coordinates[0], height: coordinates[3] - coordinates[1]).standardized
}

enum ReaderPDFTextLayer {
    static func write(into source: Data, lines: [Int: [ReaderPDFRecognizedLine]]) throws -> Data {
        guard source.count <= 256 * 1024 * 1024, lines.keys.allSatisfy({ $0 >= 0 && $0 < Int.max }) else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let pages = Dictionary(uniqueKeysWithValues: lines.map { ($0.key + 1, $0.value.map(\.ocrLine)) })
        do { return try PDFOCRTextLayer.write(into: source, pages: pages) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ReaderFailure.unsupportedPDFEdit }
    }

}

extension ReaderPDFBodyText {
    #if os(macOS)
    static func originalForeground(for selection: PDFSelection, on page: PDFPage) -> ReaderPDFAnnotationStyle.Color? {
        guard let pageRef = page.renderingPage, let bytes = try? pageContent(pageRef) else { return nil }
        return try? PDFBodyTextShows(bytes, page: pageRef).line(near: selection.bounds(for: page)).first?.foreground
    }

    static func installedFont(for selection: PDFSelection, on page: PDFPage, size: CGFloat) -> NSFont? {
        guard let pageRef = page.renderingPage, let bytes = try? pageContent(pageRef),
              let shows = try? PDFBodyTextShows(bytes).line(near: selection.bounds(for: page)),
              let resource = shows.first?.font else { return nil }
        let stream = CGPDFContentStreamCreateWithPage(pageRef)
        defer { CGPDFContentStreamRelease(stream) }
        guard let object = CGPDFContentStreamGetResource(stream, "Font", resource) else { return nil }
        var font: CGPDFDictionaryRef?
        var base: UnsafePointer<CChar>?
        guard CGPDFObjectGetValue(object, .dictionary, &font), let font,
              CGPDFDictionaryGetName(font, "BaseFont", &base), let base else { return nil }
        let name = String(cString: base).components(separatedBy: "+").last ?? ""
        let postScriptName = name.hasSuffix("-Identity-H") ? String(name.dropLast("-Identity-H".count)) : name
        return NSFont(name: postScriptName, size: size)
    }

    static func dragSource(for edit: Edit, at index: Int, in source: Data) throws -> (PDFDocument, CGRect, CGFloat?) {
        guard let original = edit.original, let provider = CGDataProvider(data: source as CFData),
              let document = CGPDFDocument(provider), (0..<document.numberOfPages).contains(index),
              let page = document.page(at: index + 1) else { throw ReaderFailure.unsupportedPDFBodyText }
        defer { withExtendedLifetime(document) {} }
        var content = try pageContent(page)
        let (stripped, baseline, bounds, _) = try removeText(original, on: PDFReadingPage.nativeText(on: page),
            geometry: PageGeometry(page), at: index, in: source, from: &content)
        guard let background = PDFDocument(data: stripped) else { throw ReaderFailure.unsupportedPDFBodyText }
        return (background, bounds, baseline.map { $0 + edit.frame.maxY - bounds.maxY })
    }
    #endif
}

extension ReaderPDFPageContent {
    static func placedImages(on page: PDFPage) -> [PlacedImage] {
        guard let raw = page.renderingPage else { return [] }
        return placedImages(on: raw)
    }

    static func imagePixels(for id: ImageID, on page: PDFPage, maximumSide: Int = 4096) throws -> CGImage {
        guard let raw = page.renderingPage else { throw ReaderFailure.unsupportedPDFEdit }
        return try imagePixels(for: id, on: raw, maximumSide: maximumSide)
    }

    static func documentWithoutImage(_ id: ImageID, at index: Int, in source: Data) throws -> PDFDocument {
        guard let original = PDFDocument(data: source), let page = original.page(at: index)?.renderingPage,
              let document = PDFDocument(data: try removingImage(id, on: index, page: page, source: source)),
              document.pageCount == original.pageCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        return document
    }

    static func objects(on page: PDFPage) -> [Object] {
        guard let ref = page.renderingPage else { return [] }
        return (try? objects(on: ref)) ?? []
    }
}

private extension IncrementalPDF {
    mutating func normalizePDFKitAnnotations() {
        // A missing object has the value null. Give PDFKit's unwritten entries an actual definition.
        for reference in unwrittenObjects { appended[reference] = Data("null".utf8) }
        for reference in objects.keys {
            guard let value = try? object(reference), case .dictionary(let entries) = value.kind else { continue }
            if let subtype = entries["Subtype"], case .name("FreeText") = subtype.kind,
               let appearance = entries["DA"], case .name(let name) = appearance.kind,
               let repaired = appearanceString(name) {
                var annotation = entries.mapValues(raw)
                annotation["DA"] = repaired
                appended[reference] = serialize(annotation)
            } else if entries["Length"] == nil, entries["Filter"] == nil,
                      let data = uncompressedFont(after: value, entries: entries) {
                var dictionary = entries.mapValues(raw)
                dictionary["Length"] = Data(String(data.count).utf8)
                var stream = serialize(dictionary)
                stream.append(Data("\nstream\n".utf8))
                stream.append(data)
                stream.append(Data("\nendstream".utf8))
                appended[reference] = stream
            }
        }
    }

    private mutating func setCatalogValue(_ value: Data?, for key: String) throws {
        guard let root = trailer["Root"], case .reference(let reference) = root.kind else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var fields = try catalogFields ?? dictionary(root).mapValues(raw)
        fields[key] = value
        catalogFields = fields
        appended[reference] = serialize(fields)
    }

    mutating func restorePageLabels(_ labels: [PDFPageLabels.LabelRange]) throws {
        guard !labels.isEmpty else { return }
        let entries = labels.map { "\($0.index) \($0.rule.pdfDictionary)" }.joined(separator: "\n")
        let tree = append(Data("<< /Nums [\n\(entries)\n] >>".utf8))
        try setCatalogValue(Data(tree.token.utf8), for: "PageLabels")
    }

    mutating func removeFlattenedForm() throws {
        for page in try pages() {
            guard let list = page.entries["Annots"], case .array(let annotations) = try resolved(list).kind else { continue }
            for annotation in annotations where matchesName(try dictionary(annotation)["Subtype"], "Widget") {
                throw ReaderFailure.unsupportedPDFEdit
            }
        }
        try setCatalogValue(nil, for: "AcroForm")
    }

    // Quartz sometimes writes each widget twice: once in the field tree and once in /Annots.
    // Only join exact dictionary copies. Names and rectangles can recur across pages.
    private struct FormWidget {
        let page: Int
        let ordinal: Int
        let pageReference: PDFObjectReference
        let reference: PDFObjectReference
        let entries: [String: PDFValue]
    }

    mutating func renameFormRoots(avoiding occupied: Set<String>) throws {
        guard let root = trailer["Root"], let form = try dictionary(root)["AcroForm"],
              let fields = try dictionary(form)["Fields"], case .array(let children) = try resolved(fields).kind,
              let provider = CGDataProvider(data: source as CFData), let document = CGPDFDocument(provider)
        else { throw ReaderFailure.unsupportedPDFEdit }
        let names = try withExtendedLifetime(document) {
            guard let catalog = document.catalog, let form = formDictionary(catalog),
                  let roots = formRoots(form), CGPDFArrayGetCount(roots) == children.count, !children.isEmpty
            else { throw ReaderFailure.unsupportedPDFEdit }
            return (0..<children.count).map { index -> String? in
                var field: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(roots, index, &field), let field else { return nil }
                return formFieldName(field)
            }
        }
        var used = occupied
        for (child, name) in zip(children, names) {
            guard case .reference(let reference) = child.kind else { throw ReaderFailure.unsupportedPDFEdit }
            let base = name.map { "Imported Form " + $0 } ?? "Imported Form"
            var unique = base
            var suffix = 2
            while !used.insert(unique).inserted {
                unique = "\(base) \(suffix)"
                suffix += 1
            }
            var entries = try dictionary(child).mapValues(raw)
            entries["T"] = pdfTextString(unique)
            appended[reference] = serialize(entries)
        }
    }

    private func formDictionary(_ catalog: CGPDFDictionaryRef) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &value) else { return nil }
        return value
    }

    private func formRoots(_ form: CGPDFDictionaryRef) -> CGPDFArrayRef? {
        var value: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(form, "Fields", &value) else { return nil }
        return value
    }

    private func formFieldName(_ field: CGPDFDictionaryRef) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(field, "T", &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    private func pdfTextString(_ name: String) -> Data {
        if name.utf8.allSatisfy({ (32...126).contains($0) }) {
            var literal = Data([40])
            for byte in name.utf8 {
                if byte == 40 || byte == 41 || byte == 92 { literal.append(92) }
                literal.append(byte)
            }
            literal.append(41)
            return literal
        }
        let utf16 = name.utf16.map { String(format: "%04X", $0) }.joined()
        return Data("<FEFF\(utf16)>".utf8)
    }

    private mutating func setFormFields(_ fields: [Data], in form: PDFValue?, hasAppearances: Bool) throws {
        var entries = try form.map { try dictionary($0).mapValues(raw) } ?? [:]
        var array = Data("[".utf8)
        for field in fields {
            array.append(field)
            array.append(32)
        }
        array.append(93)
        entries["Fields"] = array
        if case nil = form, !hasAppearances { entries["NeedAppearances"] = Data("true".utf8) }
        if let form, case .reference(let ref) = form.kind {
            appended[ref] = serialize(entries)
        } else {
            try setCatalogValue(serialize(entries), for: "AcroForm")
        }
    }

    mutating func connectFormWidgets(insertedPages: ReaderPDFInsertedPages? = nil) throws
        -> (replacements: [PDFObjectReference: PDFObjectReference], registeredFields: Bool) {
        guard let root = trailer["Root"] else { throw ReaderFailure.unsupportedPDFEdit }
        let form = try dictionary(root)["AcroForm"]
        let fields = try form.flatMap { try dictionary($0)["Fields"] }
        var canonical = Set<PDFObjectReference>()
        var byContent: [Data: [PDFObjectReference]] = [:]
        var visited = Set<PDFObjectReference>()
        func visit(_ list: PDFValue, depth: Int) throws {
            guard depth < 64, case .array(let children) = try resolved(list).kind else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            for child in children {
                guard case .reference(let reference) = child.kind, visited.insert(reference).inserted else { continue }
                let field = try dictionary(child)
                if matchesName(field["Subtype"], "Widget") {
                    canonical.insert(reference)
                    byContent[serialize(field.mapValues(raw)), default: []].append(reference)
                }
                if let kids = field["Kids"] { try visit(kids, depth: depth + 1) }
            }
        }
        if let fields { try visit(fields, depth: 0) }
        var completeAppearances = true
        var occupied = Set<PDFObjectReference>()
        var replacements: [PDFObjectReference: PDFObjectReference] = [:]
        var detached: [FormWidget] = []
        for (index, page) in try pages().enumerated() {
            guard let list = page.entries["Annots"], case .array(let annotations) = try resolved(list).kind else { continue }
            var changed = false
            var values: [Data] = []
            for (ordinal, annotation) in annotations.enumerated() {
                var value = raw(annotation)
                if case .reference(let ref) = annotation.kind {
                    let widget = try dictionary(annotation)
                    if matchesName(widget["Subtype"], "Widget") {
                        if !hasSelectedAppearance(widget) { completeAppearances = false }
                        if canonical.contains(ref) {
                            guard occupied.insert(ref).inserted else { throw ReaderFailure.unsupportedPDFEdit }
                        } else if let copies = byContent[serialize(widget.mapValues(raw))] {
                            guard copies.count == 1, let target = copies.first, occupied.insert(target).inserted
                            else { throw ReaderFailure.unsupportedPDFEdit }
                            replacements[ref] = target
                            value = Data(target.token.utf8)
                            changed = true
                        } else {
                            detached.append(FormWidget(page: index, ordinal: ordinal, pageReference: page.reference,
                                                       reference: ref, entries: widget))
                        }
                    }
                }
                values.append(value)
            }
            if changed {
                var entries = page.entries.mapValues(raw)
                var list = Data("[".utf8)
                for value in values { list.append(value); list.append(32) }
                list.append(93)
                entries["Annots"] = list
                appended[page.reference] = serialize(entries)
            }
        }
        if !detached.isEmpty {
            // Quartz can leave inserted widgets in the page annotations but omit their fields from AcroForm.
            let registered = try registerFormWidgets(detached, insertedPages: insertedPages)
            var roots: [Data] = []
            if let fields, case .array(let children) = try resolved(fields).kind { roots = children.map(raw) }
            try setFormFields(roots + registered.map { Data($0.token.utf8) }, in: form, hasAppearances: completeAppearances)
            return (replacements, true)
        }
        // Viewers may regenerate every control when Quartz leaves this flag on, discarding
        // authored button glyphs. Clear it only when every field widget can already be drawn.
        if let form, completeAppearances, !occupied.isEmpty, occupied == canonical {
            var formEntries = try dictionary(form).mapValues(raw)
            if formEntries["NeedAppearances"] == Data("true".utf8) {
                formEntries["NeedAppearances"] = Data("false".utf8)
                if case .reference(let ref) = form.kind {
                    appended[ref] = serialize(formEntries)
                } else {
                    try setCatalogValue(serialize(formEntries), for: "AcroForm")
                }
            }
        }
        return (replacements, false)
    }

    private mutating func registerFormWidgets(_ widgets: [FormWidget], insertedPages: ReaderPDFInsertedPages?) throws
        -> [PDFObjectReference] {
        guard let provider = CGDataProvider(data: source as CFData), let document = CGPDFDocument(provider)
        else { throw ReaderFailure.unsupportedPDFEdit }
        let entries: [(widget: FormWidget, path: [String])] = try withExtendedLifetime(document) {
            try widgets.map { widget in
                var list: CGPDFArrayRef?
                var annotation: CGPDFDictionaryRef?
                guard let page = document.page(at: widget.page + 1)?.dictionary,
                      CGPDFDictionaryGetArray(page, "Annots", &list), let list,
                      CGPDFArrayGetDictionary(list, widget.ordinal, &annotation), let annotation
                else { throw ReaderFailure.unsupportedPDFEdit }
                let inserted = bounds(in: widget.entries).flatMap {
                    insertedPages?.name(on: widget.page, at: widget.ordinal, bounds: $0)
                }
                guard let fullName = inserted ?? formFieldName(annotation) else { throw ReaderFailure.unsupportedPDFEdit }
                let path = fullName.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
                guard !path.isEmpty, path.count < 64, path.allSatisfy({ !$0.isEmpty })
                else { throw ReaderFailure.unsupportedPDFEdit }
                return (widget, path)
            }
        }
        var existing = Set<String>()
        withExtendedLifetime(document) {
            guard let catalog = document.catalog, let form = formDictionary(catalog),
                  let fields = formRoots(form) else { return }
            for index in 0..<CGPDFArrayGetCount(fields) {
                var field: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(fields, index, &field), let field, let key = formFieldName(field) {
                    existing.insert(key)
                }
            }
        }
        guard entries.allSatisfy({ !existing.contains($0.path[0]) }) else { throw ReaderFailure.unsupportedPDFEdit }
        return try rebuildFormFields(entries, depth: 0, parent: nil)
    }

    private mutating func rebuildFormFields(_ entries: [(widget: FormWidget, path: [String])], depth: Int,
                                            parent: PDFObjectReference?) throws -> [PDFObjectReference] {
        try Dictionary(grouping: entries, by: { $0.path[depth] }).sorted { $0.key < $1.key }.map { name, group in
            let leaves = group.filter { $0.path.count == depth + 1 }
            if leaves.isEmpty {
                let ref = append(Data())
                let children = try rebuildFormFields(group, depth: depth + 1, parent: ref)
                var field = ["T": pdfTextString(name), "Kids": Data("[\(children.map(\.token).joined(separator: " "))]".utf8)]
                if let parent { field["Parent"] = Data(parent.token.utf8) }
                appended[ref] = serialize(field)
                return ref
            }
            guard leaves.count == group.count else { throw ReaderFailure.unsupportedPDFEdit }
            return try rebuildFormLeaf(leaves.map(\.widget), named: name, parent: parent)
        }
    }

    private mutating func rebuildFormLeaf(_ widgets: [FormWidget], named name: String,
                                          parent: PDFObjectReference?) throws -> PDFObjectReference {
        guard let first = widgets.first, let type = first.entries["FT"], case .name = type.kind,
              widgets.allSatisfy({ $0.entries["FT"].map(raw) == raw(type) })
        else { throw ReaderFailure.unsupportedPDFEdit }
        let fieldKeys: Set<String> = ["T", "TU", "TM", "FT", "Ff", "V", "DV", "DA", "Q", "Opt", "TI", "I", "MaxLen", "DS", "RV"]
        let reference = widgets.count == 1 ? first.reference : append(Data())
        var field = first.entries.mapValues(raw)
        field["T"] = pdfTextString(name)
        field["Parent"] = parent.map { Data($0.token.utf8) }
        if widgets.count == 1 {
            field["P"] = Data(first.pageReference.token.utf8)
        } else {
            field = field.filter { fieldKeys.contains($0.key) || $0.key == "Parent" }
            field["Kids"] = Data("[\(widgets.map { $0.reference.token }.joined(separator: " "))]".utf8)
            for widget in widgets {
                var annotation = widget.entries.filter { !fieldKeys.contains($0.key) }.mapValues(raw)
                annotation["Parent"] = Data(reference.token.utf8)
                annotation["P"] = Data(widget.pageReference.token.utf8)
                appended[widget.reference] = serialize(annotation)
            }
        }
        appended[reference] = serialize(field)
        return reference
    }

    private func hasSelectedAppearance(_ widget: [String: PDFValue]) -> Bool {
        guard let ap = widget["AP"], let normal = (try? dictionary(ap))?["N"],
              let entries = try? dictionary(normal) else { return false }
        if entries["Length"] != nil { return true }
        guard let state = widget["AS"], case .name(let name) = state.kind,
              let selected = entries[name], let stream = try? dictionary(selected) else { return false }
        return stream["Length"] != nil
    }

    mutating func restoreButtons(_ forms: PDFButtonAppearances,
                                 canonicalWidgets: [PDFObjectReference: PDFObjectReference]) throws -> Bool {
        guard !forms.buttons.isEmpty else { return false }
        struct Widget {
            let reference: PDFObjectReference
            let entries: [String: PDFValue]
            let button: PDFButtonAppearance
        }
        let pages = try pages()
        var groups: [PDFObjectReference: [Widget]] = [:]
        for (index, buttons) in Dictionary(grouping: forms.buttons, by: \.page) {
            guard pages.indices.contains(index), let entry = pages[index].entries["Annots"],
                  case .array(let annotations) = try resolved(entry).kind else { throw ReaderFailure.unsupportedPDFEdit }
            var used = Set<PDFObjectReference>()
            let widgets = try annotations.compactMap { annotation -> (PDFObjectReference, [String: PDFValue])? in
                guard case .reference(let reference) = annotation.kind else { return nil }
                let entries = try dictionary(annotation)
                guard let subtype = entries["Subtype"], case .name("Widget") = subtype.kind else { return nil }
                return (canonicalWidgets[reference] ?? reference, entries)
            }
            for button in buttons {
                let matches = widgets.filter {
                    !used.contains($0.0) && bounds(in: $0.1)?.matches(button.bounds) == true
                }
                let position = annotations.indices.contains(button.position) ? annotations[button.position] : nil
                let expected: PDFObjectReference? = if let position, case .reference(let reference) = position.kind {
                    canonicalWidgets[reference] ?? reference
                } else { nil }
                guard let match = matches.first(where: { $0.0 == expected }) ?? (matches.count == 1 ? matches.first : nil)
                else { throw ReaderFailure.unsupportedPDFEdit }
                let (reference, entries) = match
                used.insert(reference)
                let owner: PDFObjectReference
                if entries["T"] == nil, let parent = entries["Parent"], case .reference(let field) = parent.kind {
                    owner = field
                } else {
                    owner = reference
                }
                groups[owner, default: []].append(Widget(reference: reference, entries: entries, button: button))
            }
        }

        var references: [Int: PDFObjectReference] = [:]
        var changed = false
        for (owner, widgets) in groups.sorted(by: { $0.key.number < $1.key.number }) {
            let field = try object(owner)
            guard case .dictionary(let entries) = field.kind else { throw ReaderFailure.unsupportedPDFEdit }
            let sharesField = widgets.first?.reference != owner
            if sharesField {
                guard let kids = entries["Kids"], case .array(let children) = try resolved(kids).kind else { continue }
                let references = Set(children.compactMap { child -> PDFObjectReference? in
                    if case .reference(let reference) = child.kind { return reference }
                    return nil
                })
                // Leave groups that lack an authored appearance for one of their controls to PDFKit.
                guard references == Set(widgets.map(\.reference)), references.count == children.count else { continue }
            }
            let active = Set(widgets.filter { $0.button.isOn }.map { $0.button.state })
            guard active.count <= 1 else { throw ReaderFailure.unsupportedPDFEdit }
            let state = active.first ?? "Off"
            if sharesField, !matchesName(entries["V"], state) {
                var dictionary = entries.mapValues(raw)
                dictionary["V"] = Data("/\(state)".utf8)
                appended[owner] = serialize(dictionary)
                changed = true
            }

            for widget in widgets {
                let button = widget.button
                let appearanceIsPresent = hasButtonAppearance(widget.entries, named: button.name)
                guard !appearanceIsPresent || !matchesName(widget.entries["AS"], button.state)
                        || (sharesField ? widget.entries["V"] != nil : !matchesName(widget.entries["V"], state))
                else { continue }
                var dictionary = widget.entries.mapValues(raw)
                if !appearanceIsPresent {
                    dictionary["AP"] = importAppearance(button.appearance, resources: forms.resources, references: &references)
                }
                dictionary["AS"] = Data("/\(button.state)".utf8)
                dictionary["V"] = sharesField ? nil : Data("/\(state)".utf8)
                appended[widget.reference] = serialize(dictionary)
                changed = true
            }
        }
        return changed
    }

    private func hasButtonAppearance(_ widget: [String: PDFValue], named name: String) -> Bool {
        guard let entry = widget["AP"], let appearance = try? dictionary(entry),
              let normal = appearance["N"], let states = try? dictionary(normal) else { return false }
        let decoded = ReaderPDFAnnotations.decodeName(Array(name.utf8))
        return states.keys.contains { ReaderPDFAnnotations.decodeName(Array($0.utf8)) == decoded }
    }

    private func matchesName(_ value: PDFValue?, _ name: String) -> Bool {
        guard let value, case .name(let current) = value.kind else { return false }
        return ReaderPDFAnnotations.decodeName(Array(current.utf8)) == ReaderPDFAnnotations.decodeName(Array(name.utf8))
    }

    private func bounds(in entries: [String: PDFValue]) -> CGRect? {
        guard let entry = entries["Rect"], let resolved = try? resolved(entry),
              case .array(let values) = resolved.kind, values.count == 4 else { return nil }
        let coordinates = values.compactMap { Double(String(decoding: raw($0), as: UTF8.self)) }
        guard coordinates.count == 4, coordinates.allSatisfy(\.isFinite) else { return nil }
        return CGRect(x: coordinates[0], y: coordinates[1],
                      width: coordinates[2] - coordinates[0], height: coordinates[3] - coordinates[1]).standardized
    }

    mutating func restoreAnnotationNames(_ names: [Int: [Int: String]]) throws {
        try rewriteAnnotations(names) { _, fields, name in
            guard name.utf8.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45
            }) else { throw ReaderFailure.unsupportedPDFEdit }
            fields["NM"] = Data("(\(name))".utf8)
        }
    }

    mutating func writeAnnotationReviews(_ reviews: [Int: ReaderPDFAnnotations.Review], replacing replaced: Set<Int>,
                                         on page: Page, annotationCount: Int) throws {
        guard let entry = page.entries["Annots"],
              case .array(let annotations) = try resolved(entry).kind, annotations.count == annotationCount else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        var items = annotations.map(raw)
        var removed = replaced
        for index in replaced {
            if let popup = try dictionary(annotations[index])["Popup"], case .reference(let reference) = popup.kind,
               let position = annotations.firstIndex(where: {
                   if case .reference(let candidate) = $0.kind { return candidate == reference }
                   return false
               }) {
                removed.insert(position)
            }
        }
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(secondsFromGMT: 0)
        dates.dateFormat = "'D:'yyyyMMddHHmmss'Z'"
        for (index, review) in reviews.sorted(by: { $0.key < $1.key }) {
            guard annotations.indices.contains(index), !removed.contains(index) else { throw ReaderFailure.unsupportedPDFEdit }
            let target: PDFObjectReference
            if case .reference(let reference) = annotations[index].kind {
                target = reference
            } else {
                target = append(items[index])
                items[index] = Data(target.token.utf8)
            }
            let state = review.completed ? "Completed" : "None"
            var fields = [
                "Type": Data("/Annot".utf8), "Subtype": Data("/Text".utf8), "Rect": Data("[0 0 1 1]".utf8),
                "P": Data(page.reference.token.utf8), "IRT": Data(target.token.utf8),
                "RT": Data("/R".utf8), "F": Data("26".utf8), "StateModel": Data("(Review)".utf8),
                "State": pdfTextString(state), "T": pdfTextString(review.author ?? "Synomancer")
            ]
            if let date = review.date {
                let timestamp = pdfTextString(dates.string(from: date))
                fields["CreationDate"] = timestamp
                fields["M"] = timestamp
            }
            items.append(Data(append(serialize(fields)).token.utf8))
        }
        var array = Data("[".utf8)
        for (index, item) in items.enumerated() where !removed.contains(index) {
            array.append(32)
            array.append(item)
        }
        array.append(Data(" ]".utf8))
        var fields = page.entries.mapValues(raw)
        fields["Annots"] = array
        appended[page.reference] = serialize(fields)
    }

    mutating func requireReviewAnnotationVersion() throws {
        let header = Data("%PDF-1.".utf8)
        guard source.starts(with: header), source.count > header.count, (48...52).contains(source[header.count]),
              let root = trailer["Root"] else { return }
        let catalog = try dictionary(root)
        if let version = catalog["Version"], case .name(let name) = version.kind,
           let number = Double(name), number >= 1.5 { return }
        try setCatalogValue(Data("/1.5".utf8), for: "Version")
    }

    mutating func restoreSquigglyQuadrilaterals(_ changes: [Int: [Int: [CGPoint]]]) throws {
        try rewriteAnnotations(changes, subtype: "Squiggly") { _, fields, points in
            guard points.count.isMultiple(of: 4), points.count <= ReaderPDFMark.maximumPathPoints,
                  points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { throw ReaderFailure.unsupportedPDFEdit }
            let coordinates = points.flatMap { [$0.x, $0.y] }.map {
                String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double($0))
            }
            fields["QuadPoints"] = Data(("[" + coordinates.joined(separator: " ") + "]").utf8)
        }
    }

    mutating func restoreStampNames(_ changes: [Int: [Int: String]]) throws {
        try rewriteAnnotations(changes, subtype: "Stamp") { _, fields, name in
            fields["Name"] = Data(("/" + name).utf8)
        }
    }

    mutating func restoreAnnotationGeometry(_ changes: [Int: [Int: [String: String]]]) throws {
        try rewriteAnnotations(changes) { _, fields, geometry in
            for (key, value) in geometry { fields[key] = Data(value.utf8) }
        }
        // Repairing a default appearance alone does not require PDF 1.6.
        let hasGeometry = changes.values.contains { page in
            page.values.contains { fields in fields.count > 1 || fields["DA"] == nil }
        }
        guard hasGeometry else { return }
        if let root = trailer["Root"] {
            let catalog = try dictionary(root)
            let header = Double(String(decoding: source.prefix(8).dropFirst(5), as: UTF8.self)) ?? 0
            let catalogVersion: Double = if let version = catalog["Version"], case .name(let name) = version.kind {
                Double(name) ?? 0
            } else { 0 }
            if max(header, catalogVersion) < 1.6 { try setCatalogValue(Data("/1.6".utf8), for: "Version") }
        }
    }

    mutating func restoreNoteAppearances(_ appearances: [Int: [Int: [String: PDFAppearanceValue]]],
                                         replacing keys: Set<String>, resources: [PDFAppearanceResource]) throws {
        var references: [Int: PDFObjectReference] = [:]
        try rewriteAnnotations(appearances, subtype: "Text") { output, fields, appearance in
            for key in keys {
                fields[key] = appearance[key].map { output.importAppearance($0, resources: resources, references: &references) }
            }
        }
    }

    private mutating func rewriteAnnotations<Change>(_ changes: [Int: [Int: Change]], subtype: String? = nil,
                                                      apply: (inout Self, inout [String: Data], Change) throws -> Void) throws {
        let pages = try pages()
        for (pageIndex, positions) in changes.sorted(by: { $0.key < $1.key }) {
            guard pages.indices.contains(pageIndex), let entry = pages[pageIndex].entries["Annots"],
                  case .array(let annotations) = try resolved(entry).kind else { throw ReaderFailure.unsupportedPDFEdit }
            var rewritten: [Int: Data] = [:]
            for (index, change) in positions.sorted(by: { $0.key < $1.key }) {
                guard annotations.indices.contains(index) else { throw ReaderFailure.unsupportedPDFEdit }
                let annotation = annotations[index]
                let entries = try dictionary(annotation)
                if let subtype {
                    guard case .name(subtype)? = entries["Subtype"]?.kind else { throw ReaderFailure.unsupportedPDFEdit }
                }
                var fields = entries.mapValues(raw)
                try apply(&self, &fields, change)
                let updated = serialize(fields)
                if case .reference(let ref) = annotation.kind {
                    appended[ref] = updated
                } else {
                    rewritten[index] = updated
                }
            }
            if !rewritten.isEmpty {
                var array = Data("[".utf8)
                for (index, annotation) in annotations.enumerated() {
                    array.append(Data(" ".utf8))
                    array.append(rewritten[index] ?? raw(annotation))
                }
                array.append(Data(" ]".utf8))
                var fields = pages[pageIndex].entries.mapValues(raw)
                fields["Annots"] = array
                appended[pages[pageIndex].reference] = serialize(fields)
            }
        }
    }

    mutating func restorePageLinks(_ links: [Int: [ReaderPDFInsertedPages.Link]]) throws {
        let pages = try pages()
        // PDFKit can preserve a named GoTo instead of emitting a page reference.
        // Resolve it against the written document so the same target checks apply.
        var written: PDFDocument?
        for (index, expected) in links.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard pages.indices.contains(index), let entry = pages[index].entries["Annots"],
                  case .array(let annotations) = try resolved(entry).kind else { throw ReaderFailure.unsupportedPDFEdit }
            var writtenAnnotations: [PDFAnnotation]?
            let candidates = try annotations.enumerated().compactMap {
                ordinal, annotation -> (ordinal: Int, bounds: CGRect, target: PDFObjectReference?)? in
                let fields = try dictionary(annotation)
                guard matchesName(fields["Subtype"], "Link"), let bounds = bounds(in: fields) else { return nil }
                let destination: PDFValue?
                if let action = fields["A"] {
                    guard let values = try? dictionary(action), matchesName(values["S"], "GoTo") else { return nil }
                    destination = values["D"]
                } else { destination = fields["Dest"] }
                guard let destination else { return nil }
                let value = try resolved(destination)
                switch value.kind {
                case .name, .scalar:
                    if written == nil { written = PDFDocument(data: source) }
                    guard let written, written.pageCount == pages.count else { return nil }
                    if writtenAnnotations == nil { writtenAnnotations = written.page(at: index)?.annotations }
                    guard let items = writtenAnnotations, items.indices.contains(ordinal), items[ordinal].bounds.matches(bounds),
                          let page = items[ordinal].destination?.page, page.document === written else { return nil }
                    let target = written.index(for: page)
                    guard pages.indices.contains(target) else { return nil }
                    return (ordinal, bounds, pages[target].reference)
                default: break
                }
                guard case .array(let coordinates) = value.kind, let first = coordinates.first else { return nil }
                if case .reference(let target) = first.kind { return (ordinal, bounds, target) }
                // PDFKit can emit a placeholder name and omit the nulls in an authored XYZ array.
                if case .name = first.kind, (2..<5).contains(coordinates.count), matchesName(coordinates[1], "XYZ") {
                    return (ordinal, bounds, nil)
                }
                return nil
            }
            var used = Set<Int>()
            var rewritten: [Int: Data] = [:]
            for link in expected {
                guard pages.indices.contains(link.target) else { throw ReaderFailure.unsupportedPDFEdit }
                let target = pages[link.target].reference
                let matching = candidates.filter { !used.contains($0.ordinal) && $0.bounds.matches(link.bounds) }
                let matches = matching.filter { $0.target == target }
                let byTarget = matches.first(where: { $0.ordinal == link.index }) ?? (matches.count == 1 ? matches[0] : nil)
                let placeholder = matching.first { $0.target == nil && $0.ordinal == link.index }
                guard let match = byTarget ?? placeholder
                else { throw ReaderFailure.unsupportedPDFEdit }
                let ordinal = match.ordinal
                used.insert(ordinal)
                let annotation = annotations[ordinal]
                let original = try dictionary(annotation)
                var fields = original.mapValues(raw)
                let destination = Data("[\(target.token) \(link.view)]".utf8)
                if let action = original["A"] {
                    var values = try dictionary(action).mapValues(raw)
                    values["D"] = destination
                    fields["A"] = serialize(values)
                    fields.removeValue(forKey: "Dest")
                } else { fields["Dest"] = destination }
                if case .reference(let reference) = annotation.kind {
                    appended[reference] = serialize(fields)
                } else {
                    rewritten[ordinal] = serialize(fields)
                }
            }
            if !rewritten.isEmpty {
                var array = Data("[".utf8)
                for (ordinal, annotation) in annotations.enumerated() {
                    array.append(32)
                    array.append(rewritten[ordinal] ?? raw(annotation))
                }
                array.append(Data(" ]".utf8))
                var fields = pages[index].entries.mapValues(raw)
                fields["Annots"] = array
                appended[pages[index].reference] = serialize(fields)
            }
        }
    }

    private func appearanceString(_ name: String) -> Data? {
        guard let decoded = ReaderPDFAnnotations.appearanceBytes(name) else { return nil }
        let hex = decoded.map { String(format: "%02X", $0) }.joined()
        return Data("<\(hex)>".utf8)
    }

    private func uncompressedFont(after value: PDFValue, entries: [String: PDFValue]) -> Data? {
        guard let first = entries["Length1"], case .integer(let length1) = first.kind,
              (12...source.count).contains(length1) else { return nil }
        let isType1 = entries["Length2"] != nil || entries["Length3"] != nil
        let length: Int
        if isType1 {
            guard let second = entries["Length2"], case .integer(let length2) = second.kind,
                  let third = entries["Length3"], case .integer(let length3) = third.kind,
                  (0...source.count).contains(length2), (0...source.count).contains(length3) else { return nil }
            length = length1 + length2 + length3
        } else {
            length = length1
        }
        var scanner = PDFScanner(bytes: source, cursor: value.range.upperBound)
        guard (try? scanner.token()) == "stream", scanner.cursor < source.count else { return nil }
        var start = scanner.cursor
        if source[start] == 13 { start += 1 }
        if start < source.count, source[start] == 10 { start += 1 }
        guard start > scanner.cursor, length <= source.count - start else { return nil }
        // Quartz can omit /Length while retaining the lengths of the uncompressed font sections.
        let header = Array(source[start..<(start + 4)])
        let isSFNT = header == [0, 1, 0, 0] || header == Array("true".utf8) || header == Array("OTTO".utf8)
        guard isType1 ? header.starts(with: [37, 33]) : isSFNT else { return nil }
        let end = start + length
        scanner.cursor = end
        guard (try? scanner.token()) == "endstream" else { return nil }
        return source.subdata(in: start..<end)
    }
}

extension ReaderPDFPageContent {
    // Rebuild from geometry and retained Unicode only. Never import source objects,
    // fonts, annotation appearances, incremental updates or arbitrary actions.
    static func preciseCopy(of source: Data, pages: [String], regions: [Region], style: Redaction) throws -> Data {
        let failure = ReaderFailure.storage("无法安全重建此 PDF。请检查标记或另选位图删改副本。")
        guard let doc = PDFDocument(data: source), !ReaderPDFEditing.isProtected(doc), doc.allowsDocumentChanges,
              doc.pageCount == pages.count, Set(pages).count == pages.count, !regions.isEmpty,
              regions.count <= 10000, regions.allSatisfy({ pages.contains($0.pageID) }) else { throw failure }
        let bytes = NSMutableData()
        guard let consumer = CGDataConsumer(data: bytes as CFMutableData),
              let out = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw failure }
        let grouped = Dictionary(grouping: regions, by: \.pageID)
        var expected = [String]()
        var links = [(Int, CGRect, Int, CGPoint)]()
        var transforms = [CGAffineTransform]()
        var pixelBudget = 64_000_000
        for (index, id) in pages.enumerated() {
            try Task.checkCancellation()
            guard let page = doc.page(at: index), let ref = page.renderingPage else { throw failure }
            let crop = page.bounds(for: .cropBox)
            let sideways = !page.rotation.isMultiple(of: 180)
            var paper = CGRect(origin: .zero, size: sideways ? CGSize(width: crop.height, height: crop.width) : crop.size)
            guard !paper.isEmpty, paper.width <= 14400, paper.height <= 14400 else { throw failure }
            let transform = ref.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true)
            transforms.append(transform)
            let masks = try (grouped[id] ?? []).map { try $0.clipped(to: page) }
            out.beginPDFPage([kCGPDFContextMediaBox: Data(bytes: &paper, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            out.saveGState()
            out.concatenate(transform)
            let content = try ReaderPDFBodyText.pageContent(ref)
            var expansion = ArtworkExpansion()
            try rebuildArtwork(content, page: ref, into: out, crop: crop, masks: masks, style: style,
                               expansion: &expansion, pixelBudget: &pixelBudget, failure: failure)
            let shows = try PDFBodyTextShows(expansion.text, page: ref)
            var used = Set<Range<Int>>()
            var retained = ""
            let text = (page.string ?? "") as NSString
            guard text.length <= 500_000, masks.count <= 10_000_000 / max(1, text.length) else { throw failure }
            let lines = page.selection(for: crop)?.selectionsByLine() ?? []
            for line in lines {
                try Task.checkCancellation()
                let bounds = line.bounds(for: page)
                guard !ReaderPDFBodyText.comparable(line.string ?? "").isEmpty else { continue }
                let matches = try shows.line(near: bounds)
                guard let base = matches.first, matches.allSatisfy({ used.insert($0.operand).inserted }),
                      let ink = base.foreground else { throw failure }
                for match in matches {
                    if let clip = expansion.textClips[match.operand.lowerBound], !clip.contains(bounds) { throw failure }
                }
                out.setFillColor(red: ink.red, green: ink.green, blue: ink.blue, alpha: 1)
                for part in 0..<line.numberOfTextRanges(on: page) {
                    let range = line.range(at: part, on: page)
                    guard range.location >= 0, range.location <= text.length, range.length <= text.length - range.location else { throw failure }
                    var cursor = range.location
                    while cursor < NSMaxRange(range) {
                        let glyph = text.rangeOfComposedCharacterSequence(at: cursor)
                        guard glyph.location == cursor, NSMaxRange(glyph) <= NSMaxRange(range) else { throw failure }
                        cursor = NSMaxRange(glyph)
                        let value = text.substring(with: glyph)
                        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                        guard let selection = page.selection(for: glyph) else { throw failure }
                        let box = selection.bounds(for: page)
                        guard !box.isEmpty, crop.contains(box) else { throw failure }
                        if masks.contains(where: { $0.intersects(box) }) { continue }
                        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
                        let run = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: [
                            NSAttributedString.Key(kCTFontAttributeName as String): font,
                            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
                        ]))
                        let width = CTLineGetTypographicBounds(run, nil, nil, nil)
                        guard width > 0 else { throw failure }
                        out.textMatrix = CGAffineTransform(scaleX: box.width / width,
                            y: box.height / (CTFontGetAscent(font) + CTFontGetDescent(font)))
                        out.textPosition = CGPoint(x: box.minX, y: base.origin.y)
                        CTLineDraw(run, out)
                        retained += value
                    }
                }
            }
            guard used.count == shows.shows.count else { throw failure }
            expected.append(ReaderPDFBodyText.comparable(retained))
            for annotation in page.annotations where !masks.contains(where: { $0.intersects(annotation.bounds) }) {
                guard annotation.type == "Link", let target = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination,
                      let targetPage = target.page, pages.indices.contains(doc.index(for: targetPage)) else { continue }
                links.append((index, annotation.bounds.applying(transform), doc.index(for: targetPage), target.point))
            }
            out.setFillColor(gray: style == .blackout ? 0 : 1, alpha: 1)
            for mask in masks { out.fill(mask) }
            out.restoreGState()
            out.endPDFPage()
        }
        out.closePDF()
        guard let native = PDFDocument(data: bytes as Data) else { throw failure }
        // PDFKit needs a new owning document to serialize cross-page destinations.
        let clean = PDFDocument()
        for n in pages.indices {
            guard let page = native.page(at: n) else { throw failure }
            clean.insert(page, at: n)
        }
        func destination(_ index: Int, _ point: CGPoint) throws -> PDFDestination {
            guard let page = clean.page(at: index) else { throw failure }
            let mapped = point.applying(transforms[index])
            return PDFDestination(page: page, at: page.bounds(for: .mediaBox).contains(mapped) ? mapped : .zero)
        }
        for (index, rect, target, point) in links {
            let link = PDFAnnotation(bounds: rect, forType: .link, withProperties: nil)
            link.destination = try destination(target, point)
            clean.page(at: index)?.addAnnotation(link)
        }
        if let root = doc.outlineRoot {
            let safe = PDFOutline()
            var visited = Set<ObjectIdentifier>()
            func copy(_ parent: PDFOutline, _ output: PDFOutline, depth: Int) throws {
                guard depth < 64, visited.insert(ObjectIdentifier(parent)).inserted else { throw failure }
                for i in 0..<parent.numberOfChildren {
                    guard let entry = parent.child(at: i) else { throw failure }
                    let node = PDFOutline()
                    node.label = "§ \(i + 1)"
                    if let dest = entry.destination ?? (entry.action as? PDFActionGoTo)?.destination, let page = dest.page {
                        let n = doc.index(for: page)
                        guard pages.indices.contains(n) else { throw failure }
                        node.label = "Page \(n + 1)"
                        node.destination = try destination(n, dest.point)
                    }
                    output.insertChild(node, at: i)
                    try copy(entry, node, depth: depth + 1)
                }
            }
            try copy(root, safe, depth: 0)
            clean.outlineRoot = safe
        }
        guard let generated = clean.dataRepresentation() else { throw failure }
        let data = generated.range(of: Data("/Interpolate".utf8)) == nil
            ? generated : try IncrementalPDF(source: generated).withoutImageInterpolation()
        guard let check = PDFDocument(data: data), check.pageCount == pages.count else { throw failure }
        guard check.outlineRoot?.numberOfChildren == clean.outlineRoot?.numberOfChildren else { throw failure }
        for (index, rect, target, _) in links {
            guard let page = check.page(at: index), page.annotations.contains(where: {
                guard let destination = $0.destination ?? ($0.action as? PDFActionGoTo)?.destination,
                      let linked = destination.page else { return false }
                return check.index(for: linked) == target && abs($0.bounds.minX - rect.minX) < 0.1 &&
                    abs($0.bounds.minY - rect.minY) < 0.1
            }) else { throw failure }
        }
        for i in pages.indices {
            guard let page = check.page(at: i), ReaderPDFBodyText.comparable(page.string ?? "") == expected[i] else { throw failure }
        }
        return data
    }

    // Re-encode only decoded samples. An output mask or a clipping path alone
    // would leave the original pixels available to an image extractor.
    private static func replayImage(_ stream: CGPDFStreamRef, into out: CGContext,
                                    placement: CGAffineTransform, crop: CGRect, masks: [CGRect],
                                    style: Redaction, pixelBudget: inout Int, failure: Error) throws {
        guard let dict = CGPDFStreamGetDictionary(stream),
              abs(placement.a * placement.d - placement.b * placement.c) > 1e-6 else { throw failure }
        let unit = PlacedImage.unitSquare
        let frame = unit.applying(placement)
        guard crop.contains(frame) else { throw failure }
        if masks.contains(where: { $0.contains(frame) }) { return }
        var w = 0, h = 0, bits = 0
        var space: UnsafePointer<CChar>?
        for key in ["ImageMask", "Decode", "Alternates", "OC", "SMaskInData"] {
            var value: CGPDFObjectRef?
            guard !CGPDFDictionaryGetObject(dict, key, &value) else { throw failure }
        }
        guard CGPDFDictionaryGetInteger(dict, "Width", &w), CGPDFDictionaryGetInteger(dict, "Height", &h),
              (1...16384).contains(w), (1...16384).contains(h), w * h <= min(16_000_000, pixelBudget),
              CGPDFDictionaryGetInteger(dict, "BitsPerComponent", &bits), bits == 8,
              CGPDFDictionaryGetName(dict, "ColorSpace", &space), let space else { throw failure }
        pixelBudget -= w * h
        var channels: Int
        switch String(cString: space) {
        case "DeviceRGB": channels = 3
        case "DeviceGray": channels = 1
        default: throw failure
        }
        var format = CGPDFDataFormat.raw
        guard var samples = CGPDFStreamCopyData(stream, &format) as Data? else { throw failure }
        if format == .jpegEncoded {
            // Decode before editing. Never pass the source JPEG or its metadata to the PDF writer.
            guard let provider = CGDataProvider(data: samples as CFData),
                  let decoded = CGImage(jpegDataProviderSource: provider, decode: nil,
                                        shouldInterpolate: false, intent: .defaultIntent),
                  decoded.width == w, decoded.height == h, decoded.colorSpace?.numberOfComponents == channels,
                  let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let buffer = bitmap.data else { throw failure }
            bitmap.draw(decoded, in: CGRect(x: 0, y: 0, width: w, height: h))
            channels = 4
            samples = Data(bytes: buffer, count: w * h * channels)
        } else if format != .raw { throw failure }
        guard samples.count == w * h * channels else { throw failure }
        let alpha = try opacity(dict, width: &w, height: &h, channels: channels, samples: &samples,
                                pixelBudget: &pixelBudget, failure: failure)
        try drawSamples(samples, alpha: alpha, width: w, height: h, channels: channels, into: out,
                        placement: placement, masks: masks, style: style, failure: failure)
    }

    private static func opacity(_ dict: CGPDFDictionaryRef, width w: inout Int, height h: inout Int,
                                channels: Int, samples: inout Data, pixelBudget: inout Int, failure: Error) throws -> Data? {
        var soft: CGPDFObjectRef?
        var hard: CGPDFObjectRef?
        CGPDFDictionaryGetObject(dict, "SMask", &soft)
        CGPDFDictionaryGetObject(dict, "Mask", &hard)
        guard let mask = soft ?? hard else { return nil }
        guard soft == nil || hard == nil else { throw failure }
        var ranges: CGPDFArrayRef?
        if hard != nil, CGPDFObjectGetValue(mask, .array, &ranges), let ranges {
            guard channels <= 3, CGPDFArrayGetCount(ranges) == channels * 2 else { throw failure }
            var keys = [ClosedRange<Int>]()
            for i in 0..<channels {
                var low = 0, high = 0
                guard CGPDFArrayGetInteger(ranges, i * 2, &low), CGPDFArrayGetInteger(ranges, i * 2 + 1, &high),
                      low >= 0, low <= high, high <= 255 else { throw failure }
                keys.append(low...high)
            }
            var result = Data(repeating: 255, count: w * h)
            for i in 0..<(w * h) where keys.indices.allSatisfy({ keys[$0].contains(Int(samples[i * channels + $0])) }) {
                result[i] = 0
            }
            return result
        }
        var source: CGPDFStreamRef?
        var width = 0, height = 0, bits = 0
        var subtype: UnsafePointer<CChar>?
        guard CGPDFObjectGetValue(mask, .stream, &source), let source, let keys = CGPDFStreamGetDictionary(source),
              CGPDFDictionaryGetName(keys, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image",
              CGPDFDictionaryGetInteger(keys, "Width", &width), (1...16384).contains(width),
              CGPDFDictionaryGetInteger(keys, "Height", &height), (1...16384).contains(height) else { throw failure }
        // Use an exact common grid. Downsampling a high-resolution mask could reveal
        // samples that were originally hidden, even away from the redaction.
        func common(_ a: Int, _ b: Int) -> Int {
            var x = a, y = b
            while y != 0 { (x, y) = (y, x % y) }
            return a / x * b
        }
        let columns = common(w, width), rows = common(h, height)
        guard columns <= 16384, rows <= 16384, columns * rows <= 16_000_000,
              columns * rows - w * h <= pixelBudget else { throw failure }
        var interpolated: CGPDFBoolean = 0
        if columns != w || rows != h || columns != width || rows != height {
            for dictionary in [dict, keys] {
                guard !CGPDFDictionaryGetBoolean(dictionary, "Interpolate", &interpolated) || interpolated == 0 else { throw failure }
            }
        }
        pixelBudget -= columns * rows - w * h
        func expand(_ input: Data, _ sourceWidth: Int, _ sourceHeight: Int, _ components: Int) throws -> Data {
            if sourceWidth == columns && sourceHeight == rows { return input }
            var output = Data(count: columns * rows * components)
            try output.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                try input.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for y in 0..<rows {
                        try Task.checkCancellation()
                        for x in 0..<columns {
                            let index = (y * sourceHeight / rows * sourceWidth + x * sourceWidth / columns) * components
                            let target = (y * columns + x) * components
                            for c in 0..<components { dst[target + c] = src[index + c] }
                        }
                    }
                }
            }
            return output
        }
        for key in ["Matte", "SMask", "Mask", "Decode", "SMaskInData", "OC"] {
            var value: CGPDFObjectRef?
            guard !CGPDFDictionaryGetObject(keys, key, &value) else { throw failure }
        }
        var format = CGPDFDataFormat.raw
        guard let data = CGPDFStreamCopyData(source, &format) as Data?, format == .raw else { throw failure }
        var stencil: CGPDFBoolean = 0
        CGPDFDictionaryGetBoolean(keys, "ImageMask", &stencil)
        let opacity: Data
        if soft != nil {
            var space: UnsafePointer<CChar>?
            guard stencil == 0, CGPDFDictionaryGetName(keys, "ColorSpace", &space), let space,
                  String(cString: space) == "DeviceGray", CGPDFDictionaryGetInteger(keys, "BitsPerComponent", &bits),
                  bits == 8, data.count == width * height else { throw failure }
            opacity = data
        } else {
            let stride = (width + 7) / 8
            guard stencil != 0, data.count == stride * height,
                  !CGPDFDictionaryGetInteger(keys, "BitsPerComponent", &bits) || bits == 1 else { throw failure }
            var result = Data(repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width where data[y * stride + x / 8] & (128 >> (x % 8)) == 0 { result[y * width + x] = 255 }
            }
            opacity = result
        }
        samples = try expand(samples, w, h, channels)
        w = columns
        h = rows
        return try expand(opacity, width, height, 1)
    }

    private static func drawSamples(_ input: Data, alpha: Data?, width w: Int, height h: Int, channels count: Int,
                                    into out: CGContext, placement: CGAffineTransform, masks: [CGRect],
                                    style: Redaction, failure: Error) throws {
        var samples = input
        var channels = count
        if let alpha {
            // Discard invisible color samples. Rebuild opacity from scratch and overwrite
            // both color and alpha in every marked pixel, including erase mode.
            samples = Data(count: w * h * 4)
            samples.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                input.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                    for i in 0..<(w * h) {
                        let a = Int(alpha[i])
                        for channel in 0..<3 {
                            let value = Int(source[i * count + (count == 1 ? 0 : channel)])
                            output[i * 4 + channel] = UInt8((value * a + 127) / 255)
                        }
                        output[i * 4 + 3] = UInt8(a)
                    }
                }
            }
            channels = 4
        }
        let stride = w * channels
        let unit = PlacedImage.unitSquare
        let frame = unit.applying(placement)
        let inverse = placement.inverted()
        var remaining = 4 * w * h
        for mask in masks where mask.intersects(frame) {
            guard (placement.b == 0 && placement.c == 0) || (placement.a == 0 && placement.d == 0) else {
                throw failure
            }
            let box = mask.applying(inverse).intersection(unit)
            guard !box.isEmpty else { continue }
            let left = Int(floor(box.minX * CGFloat(w)))
            let right = min(w, Int(ceil(box.maxX * CGFloat(w))))
            let top = max(0, h - Int(ceil(box.maxY * CGFloat(h))))
            let bottom = h - Int(floor(box.minY * CGFloat(h)))
            remaining -= (bottom - top) * (right - left)
            guard remaining >= 0 else { throw failure }
            // Round outward to whole pixels and match the overlay color at subpixel edges.
            samples.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for row in top..<bottom {
                    let start = row * stride + left * channels
                    memset(bytes.baseAddress!.advanced(by: start), style == .erase ? 255 : 0, (right - left) * channels)
                    if alpha != nil {
                        for column in left..<right { bytes[row * stride + column * 4 + 3] = 255 }
                    }
                }
            }
        }
        let info: CGImageAlphaInfo = alpha != nil ? .premultipliedLast : (channels == 4 ? .noneSkipLast : .none)
        guard let provider = CGDataProvider(data: samples as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: channels * 8,
                                  bytesPerRow: stride, space: channels == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: info.rawValue),
                                  provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else { throw failure }
        out.draw(image, in: unit)
    }

    private struct ArtworkExpansion {
        var text = Data()
        var textClips = [Int: CGRect]()
        var remainingBytes = 32 * 1024 * 1024
        var remainingForms = 512
    }

    // A clip in a PDF output stream would leave the complete source object extractable.
    // Composite only the non-text layer of affected pages and scrub the final pixels.
    private static func rebuildArtwork(_ content: Data, page: CGPDFPage, into out: CGContext, crop: CGRect,
                                       masks: [CGRect], style: Redaction, expansion: inout ArtworkExpansion,
                                       pixelBudget: inout Int, failure: Error) throws {
        let resources = imageResources(on: page)
        var remaining = 32 * 1024 * 1024
        var forms = 512
        func needsBitmap(_ data: Data, _ objects: CGPDFDictionaryRef?, _ level: Int) throws -> Bool {
            guard level <= 12, data.count <= remaining else { throw failure }
            remaining -= data.count
            var scanner = PDFScanner(bytes: data, cursor: 0)
            var args = [PDFValue]()
            var fullCrop = false
            var transformed = false
            while let token = try scanner.contentValue() {
                guard let op = token.keyword else {
                    guard args.count < 512 else { throw failure }
                    args.append(token.value)
                    continue
                }
                defer { args.removeAll(keepingCapacity: true) }
                if op == "gs" || (["W", "W*"].contains(op) && !fullCrop) { return true }
                fullCrop = false
                if op == "cm" { transformed = true }
                if op == "re", !transformed, level == 0 {
                    let v = args.compactMap { Double(String(decoding: data[$0.range], as: UTF8.self)) }
                    fullCrop = v == [Double(crop.minX), Double(crop.minY), Double(crop.width), Double(crop.height)]
                }
                if op == "BI" { _ = try scanner.inlineImage() }
                if op == "Do", let objects, case .name(let name) = args.last?.kind {
                    var stream: CGPDFStreamRef?
                    var type: UnsafePointer<CChar>?
                    guard CGPDFDictionaryGetStream(objects, name, &stream), let stream,
                          let dict = CGPDFStreamGetDictionary(stream),
                          CGPDFDictionaryGetName(dict, "Subtype", &type), let type else { throw failure }
                    if String(cString: type) == "Form" {
                        guard forms > 0 else { throw failure }
                        forms -= 1
                        var entry: CGPDFObjectRef?
                        if CGPDFDictionaryGetObject(dict, "Group", &entry) { return true }
                        var local: CGPDFDictionaryRef?
                        var children: CGPDFDictionaryRef? = objects
                        if CGPDFDictionaryGetDictionary(dict, "Resources", &local), let local {
                            children = nil
                            CGPDFDictionaryGetDictionary(local, "XObject", &children)
                        }
                        var format = CGPDFDataFormat.raw
                        guard let body = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw else { throw failure }
                        if try needsBitmap(body, children, level + 1) { return true }
                    }
                }
            }
            return false
        }
        let composite = try needsBitmap(content, resources, 0)
        let target: CGContext
        if composite {
            let w = Int(ceil(crop.width * 2)), h = Int(ceil(crop.height * 2))
            guard w > 0, h > 0, w * h <= min(16_000_000, pixelBudget),
                  let bitmap = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw failure }
            pixelBudget -= w * h
            bitmap.scaleBy(x: CGFloat(w) / crop.width, y: CGFloat(h) / crop.height)
            bitmap.translateBy(x: -crop.minX, y: -crop.minY)
            bitmap.interpolationQuality = .none
            target = bitmap
        } else { target = out }
        try replayArtwork(content, resources: resources, states: imageResources(on: page, key: "ExtGState"),
                          composite: composite, restricted: false, into: target, initial: target.ctm,
                          crop: crop, masks: masks, style: style, level: 0, expansion: &expansion,
                          pixelBudget: &pixelBudget, failure: failure)
        if composite {
            let matrix = target.ctm
            target.concatenate(matrix.inverted())
            target.setShouldAntialias(false)
            for region in masks { target.clear(region.applying(matrix).integral) }
            guard let image = target.makeImage() else { throw failure }
            out.draw(image, in: crop)
        }
    }

    private static func replayArtwork(_ content: Data, resources: CGPDFDictionaryRef?, states: CGPDFDictionaryRef?,
                                      composite: Bool, restricted: Bool, into out: CGContext,
                                      initial: CGAffineTransform, crop: CGRect, masks: [CGRect], style: Redaction,
                                      level: Int, expansion: inout ArtworkExpansion,
                                      pixelBudget: inout Int, failure: Error) throws {
        guard level <= 12, content.count <= expansion.remainingBytes else { throw failure }
        expansion.remainingBytes -= content.count
        var copied = 0
        var scanner = PDFScanner(bytes: content, cursor: 0)
        var operands = [PDFValue]()
        var depth = 0
        var inText = false
        var restrictedAt: Int? = restricted ? 0 : nil
        var clipping = false
        out.saveGState()
        defer {
            for _ in 0...depth { out.restoreGState() }
        }
        while let token = try scanner.contentValue() {
            try Task.checkCancellation()
            guard let op = token.keyword else {
                guard operands.count < 512 else { throw failure }
                operands.append(token.value)
                continue
            }
            if clipping && op != "n" { throw failure }
            if level > 0, ["Tj", "TJ", "'", "\""].contains(op), let last = operands.last {
                expansion.textClips[expansion.text.count + last.range.lowerBound - copied] = crop
            }
            defer { operands.removeAll(keepingCapacity: true) }
            func args(_ n: Int) throws -> [CGFloat] {
                guard operands.count == n else { throw failure }
                return try operands.map {
                    guard let x = Double(String(decoding: content[$0.range], as: UTF8.self)), abs(x) < 1e7 else { throw failure }
                    return CGFloat(x)
                }
            }
            switch op {
            case "BT": guard !inText, restrictedAt == nil else { throw failure }; inText = true
            case "ET": guard inText else { throw failure }; inText = false
            case "Tm","Td","TD","T*","Tj","TJ","'","\"","Tf","TL","Tw","Tc","Tz": break
            case "Tr","Ts": guard try args(1)[0] == 0 else { throw failure }
            case "q": guard depth < 64 else { throw failure }; depth += 1; out.saveGState()
            case "Q":
                guard depth > 0 else { throw failure }
                if restrictedAt == depth { restrictedAt = nil }
                depth -= 1
                out.restoreGState()
            case "gs":
                var state: CGPDFDictionaryRef?
                guard composite, !inText, operands.count == 1, case .name(let name) = operands[0].kind, let states,
                      CGPDFDictionaryGetDictionary(states, name, &state), let state else { throw failure }
                var supported = true
                CGPDFDictionaryApplyBlock(state, { key, _, _ in
                    supported = supported && ["Type", "ca", "CA", "BM"].contains(String(cString: key))
                    return supported
                }, nil)
                var alpha: CGPDFReal = 1, stroke: CGPDFReal = 1
                var blend: UnsafePointer<CChar>?
                var value: CGPDFObjectRef?
                guard supported, CGPDFDictionaryGetNumber(state, "ca", &alpha), (0...1).contains(alpha),
                      CGPDFDictionaryGetNumber(state, "CA", &stroke), stroke == alpha else { throw failure }
                if CGPDFDictionaryGetObject(state, "BM", &value) {
                    guard CGPDFDictionaryGetName(state, "BM", &blend), let blend, String(cString: blend) == "Normal" else { throw failure }
                }
                out.setAlpha(alpha)
                restrictedAt = restrictedAt ?? depth
            case "cm":
                let v = try args(6)
                out.concatenate(.init(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5]))
            case "BI":
                guard !inText, operands.isEmpty else { throw failure }
                let image = try scanner.inlineImage()
                expansion.text.append(content[copied..<token.value.range.lowerBound])
                expansion.text.append(10)
                copied = scanner.cursor
                let placement = out.ctm.concatenating(initial.inverted())
                let frame = PlacedImage.unitSquare.applying(placement)
                guard abs(placement.a * placement.d - placement.b * placement.c) > 1e-6,
                      crop.contains(frame), image.width * image.height <= pixelBudget else { throw failure }
                pixelBudget -= image.width * image.height
                if !masks.contains(where: { $0.contains(frame) }) {
                    try drawSamples(image.samples, alpha: nil, width: image.width, height: image.height,
                                    channels: image.channels, into: out, placement: placement,
                                    masks: masks, style: style, failure: failure)
                }
            case "Do":
                var stream: CGPDFStreamRef?
                var subtype: UnsafePointer<CChar>?
                guard !inText, operands.count == 1, case .name(let name) = operands[0].kind,
                      !name.contains("#"), let resources, CGPDFDictionaryGetStream(resources, name, &stream),
                      let stream, let dict = CGPDFStreamGetDictionary(stream),
                      CGPDFDictionaryGetName(dict, "Subtype", &subtype), let subtype else { throw failure }
                let placement = out.ctm.concatenating(initial.inverted())
                switch String(cString: subtype) {
                case "Image":
                    try replayImage(stream, into: out, placement: placement, crop: crop, masks: masks,
                                    style: style, pixelBudget: &pixelBudget, failure: failure)
                case "Form":
                    guard level < 12, expansion.remainingForms > 0, out.isPathEmpty else { throw failure }
                    expansion.remainingForms -= 1
                    let (matrix, bbox) = try formGeometry(dict, failure: failure)
                    let transform = matrix.concatenating(placement)
                    guard abs(transform.a * transform.d - transform.b * transform.c) > 1e-6,
                          (transform.b == 0 && transform.c == 0) || (transform.a == 0 && transform.d == 0) else { throw failure }
                    let clip = crop.intersection(bbox.applying(transform))
                    guard !clip.isEmpty else { throw failure }
                    var local: CGPDFDictionaryRef? = resources
                    var localStates = states
                    var entry: CGPDFObjectRef?
                    var isolated = false
                    if CGPDFDictionaryGetObject(dict, "Group", &entry) {
                        var group: CGPDFDictionaryRef?
                        var type: UnsafePointer<CChar>?
                        guard composite, CGPDFDictionaryGetDictionary(dict, "Group", &group), let group,
                              CGPDFDictionaryGetName(group, "S", &type), let type, String(cString: type) == "Transparency"
                        else { throw failure }
                        var flag: CGPDFBoolean = 0
                        if CGPDFDictionaryGetObject(group, "K", &entry) {
                            guard CGPDFDictionaryGetBoolean(group, "K", &flag), flag == 0 else { throw failure }
                        }
                        if CGPDFDictionaryGetObject(group, "I", &entry) {
                            guard CGPDFDictionaryGetBoolean(group, "I", &flag) else { throw failure }
                            isolated = flag != 0
                        }
                        if CGPDFDictionaryGetObject(group, "CS", &entry) {
                            var color: UnsafePointer<CChar>?
                            guard CGPDFDictionaryGetName(group, "CS", &color), let color, String(cString: color) == "DeviceRGB"
                            else { throw failure }
                        }
                        guard isolated || restrictedAt == nil else { throw failure }
                    }
                    if CGPDFDictionaryGetObject(dict, "Resources", &entry) {
                        var dictionary: CGPDFDictionaryRef?
                        guard CGPDFDictionaryGetDictionary(dict, "Resources", &dictionary), let dictionary else { throw failure }
                        local = nil
                        localStates = nil
                        CGPDFDictionaryGetDictionary(dictionary, "XObject", &local)
                        CGPDFDictionaryGetDictionary(dictionary, "ExtGState", &localStates)
                    }
                    var format = CGPDFDataFormat.raw
                    guard let body = CGPDFStreamCopyData(stream, &format) as Data?, format == .raw else { throw failure }
                    // Flatten only the positioning program for text matching. The source
                    // Form and its resources never enter the new document.
                    expansion.text.append(content[copied..<operands[0].range.lowerBound])
                    let values = [matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty]
                    let numbers = values.map { String(format: "%.12f", locale: Locale(identifier: "en_US_POSIX"), Double($0)) }
                    expansion.text.append(Data(("\nq " + numbers.joined(separator: " ") + " cm\n").utf8))
                    copied = scanner.cursor
                    out.saveGState()
                    defer { out.restoreGState() }
                    out.concatenate(matrix)
                    if isolated { out.beginTransparencyLayer(auxiliaryInfo: nil) }
                    defer { if isolated { out.endTransparencyLayer() } }
                    try replayArtwork(body, resources: local, states: localStates, composite: composite,
                                      restricted: restrictedAt != nil, into: out, initial: initial, crop: clip,
                                      masks: masks, style: style, level: level + 1, expansion: &expansion,
                                      pixelBudget: &pixelBudget, failure: failure)
                    expansion.text.append(Data("\nQ\n".utf8))
                default: throw failure
                }
            case "cs", "CS":
                if level > 0 {
                    guard operands.count == 1, case .name(let name) = operands[0].kind,
                          ["DeviceGray", "DeviceRGB"].contains(name) else { throw failure }
                }
            case "sc", "SC", "scn", "SCN":
                let v = try args(operands.count)
                guard v.allSatisfy({ (0...1).contains($0) }) else { throw failure }
                let fill = op.first == "s"
                switch v.count {
                case 1:
                    if fill { out.setFillColor(gray: v[0], alpha: 1) } else { out.setStrokeColor(gray: v[0], alpha: 1) }
                case 3:
                    if fill { out.setFillColor(red: v[0], green: v[1], blue: v[2], alpha: 1) }
                    else { out.setStrokeColor(red: v[0], green: v[1], blue: v[2], alpha: 1) }
                default: throw failure
                }
            case "w": out.setLineWidth(try args(1)[0])
            case "g": out.setFillColor(gray: try args(1)[0], alpha: 1)
            case "G": out.setStrokeColor(gray: try args(1)[0], alpha: 1)
            case "rg","RG":
                let v = try args(3)
                if op == "rg" { out.setFillColor(red: v[0], green: v[1], blue: v[2], alpha: 1) }
                else { out.setStrokeColor(red: v[0], green: v[1], blue: v[2], alpha: 1) }
            case "m","l":
                let v = try args(2)
                let p = CGPoint(x: v[0], y: v[1])
                if op == "m" { out.move(to: p) } else { out.addLine(to: p) }
            case "re":
                let v = try args(4)
                out.addRect(CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
            case "c":
                let v = try args(6)
                out.addCurve(to: .init(x: v[4], y: v[5]), control1: .init(x: v[0], y: v[1]), control2: .init(x: v[2], y: v[3]))
            case "h": out.closePath()
            case "W", "W*":
                var rect = CGRect.zero
                guard !inText, !out.isPathEmpty else { throw failure }
                if !(out.ctm == initial && out.path?.isRect(&rect) == true && rect.contains(crop)) {
                    guard composite else { throw failure }
                    out.clip(using: op == "W*" ? .evenOdd : .winding)
                    restrictedAt = restrictedAt ?? depth
                }
                clipping = true
            case "n":
                clipping = false
                out.beginPath()
            case "f","F","f*","S","B","B*","s","b","b*":
                guard !inText else { throw failure }
                if ["s","b","b*"].contains(op) { out.closePath() }
                guard let path = out.path else { throw failure }
                var area = out.boundingBoxOfPath
                if ["S","s","B","B*","b","b*"].contains(op) {
                    out.replacePathWithStrokedPath()
                    area = area.union(out.boundingBoxOfPath)
                    out.beginPath()
                    out.addPath(path)
                }
                let bounds = area.applying(out.ctm.concatenating(initial.inverted()))
                guard level == 0 || crop.contains(bounds) else { throw failure }
                if masks.contains(where: { $0.contains(bounds) }) {
                    out.beginPath()
                    continue
                }
                if !composite && masks.contains(where: { $0.intersects(bounds) }) {
                    // Rebuild plain rectangular backgrounds as disjoint strips. A clip
                    // would retain the complete path in the exported content stream.
                    var rect = CGRect.zero
                    let transform = out.ctm.concatenating(initial.inverted())
                    guard ["f","F","f*"].contains(op), path.isRect(&rect),
                          transform.b == 0, transform.c == 0, transform.a * transform.d != 0 else { throw failure }
                    var pieces = [rect.standardized]
                    for mask in masks where mask.intersects(bounds) {
                        let cut = mask.applying(transform.inverted())
                        var next = [CGRect]()
                        for piece in pieces {
                            let hole = piece.intersection(cut)
                            if hole.isEmpty { next.append(piece); continue }
                            func add(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
                                if width > 0, height > 0 { next.append(CGRect(x: x, y: y, width: width, height: height)) }
                            }
                            add(piece.minX, piece.minY, piece.width, hole.minY - piece.minY)
                            add(piece.minX, hole.maxY, piece.width, piece.maxY - hole.maxY)
                            add(piece.minX, hole.minY, hole.minX - piece.minX, hole.height)
                            add(hole.maxX, hole.minY, piece.maxX - hole.maxX, hole.height)
                        }
                        guard next.count <= 512 else { throw failure }
                        pieces = next
                    }
                    out.beginPath()
                    for piece in pieces { out.fill(piece) }
                    continue
                }
                switch op {
                case "S","s": out.strokePath()
                case "B","b": out.drawPath(using: .fillStroke)
                case "B*","b*": out.drawPath(using: .eoFillStroke)
                default: out.drawPath(using: op == "f*" ? .eoFill : .fill)
                }
            default: throw failure
            }
        }
        guard depth == 0, !inText, !clipping, out.isPathEmpty, operands.isEmpty else { throw failure }
        expansion.text.append(content[copied...])
    }
}
