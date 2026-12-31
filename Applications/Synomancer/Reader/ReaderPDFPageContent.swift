import CoreGraphics
import Foundation
import PDFCore
import class PDFRenderer.PDFMetalDocument

extension ReaderPDFPageContent.Region {
    func clipped(to page: PDFPage) throws -> CGRect {
        try clipped(to: page.bounds(for: .cropBox))
    }
}

extension ReaderPDFPageContent {
    // Resolve the displayed destination from the current PDF, including
    // native GoTo actions and links stored directly on the annotation.
    enum LinkTarget: Equatable {
        case page(Int)
        case web(URL)
        case unknown

        var clipboardText: String? {
            switch self {
            case .page(let number): "#page=\(number)"
            case .web(let url): url.absoluteString
            case .unknown: nil
            }
        }

        init(_ annotation: PDFAnnotation, in document: PDFDocument) {
            let destination = annotation.destination ?? (annotation.action as? PDFActionGoTo)?.destination
            if let page = destination?.page, page.document === document {
                let index = document.index(for: page)
                if (0..<document.pageCount).contains(index) {
                    self = .page(index + 1)
                    return
                }
            }
            if let url = (annotation.action as? PDFActionURL)?.url ?? annotation.url {
                self = .web(url)
            } else {
                self = .unknown
            }
        }
    }

    static func addLink(_ edit: Link, to document: PDFDocument, pageIDs: [String]) throws {
        guard document.allowsDocumentChanges, edit.regions.count <= 512 else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let previous: (PDFPage, PDFAnnotation)?
        if let target = edit.replacing {
            guard let index = pageIDs.firstIndex(of: target.pageID), let page = document.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let matches = page.annotations.filter { $0.type == "Link" && $0.bounds == target.bounds }
            guard matches.indices.contains(target.occurrence) else { throw ReaderFailure.unsupportedPDFEdit }
            previous = (page, matches[target.occurrence])
        } else {
            previous = nil
        }
        if edit.preservesDestination == true {
            guard let target = edit.replacing, let (page, annotation) = previous,
                  edit.regions.count == 1, let region = edit.regions.first, region.pageID == target.pageID else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            annotation.bounds = try region.clipped(to: page)
            return
        }
        guard let target = edit.destination else {
            guard let (page, annotation) = previous, edit.regions.isEmpty else { throw ReaderFailure.unsupportedPDFEdit }
            page.removeAnnotation(annotation)
            return
        }
        guard !edit.regions.isEmpty,
              edit.replacing.map({ edit.regions.count == 1 && edit.regions.first?.pageID == $0.pageID }) ?? true else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let action: PDFActionURL?
        let destination: PDFDestination?
        switch target {
        case .web(let url):
            guard url.absoluteString.utf8.count <= 4096, ExternalLink.isWebURL(url) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            action = PDFActionURL(url: url)
            destination = nil
        case .page(let id):
            guard let index = pageIDs.firstIndex(of: id), let page = document.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let box = page.bounds(for: .cropBox)
            let starts: [CGPoint] = [
                CGPoint(x: box.minX, y: box.maxY), CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY),
            ]
            let quarterTurns = ((page.rotation / 90) % 4 + 4) % 4
            action = nil
            destination = PDFDestination(page: page, at: starts[quarterTurns])
        }
        let links = try edit.regions.map { region in
            guard let index = pageIDs.firstIndex(of: region.pageID), let page = document.page(at: index) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let annotation = PDFAnnotation(bounds: try region.clipped(to: page), forType: .link, withProperties: nil)
            let border = PDFBorder()
            border.lineWidth = 0
            annotation.border = border
            if let action { annotation.action = action }
            if let destination { annotation.destination = destination }
            return (page, annotation)
        }
        if let (page, annotation) = previous { page.removeAnnotation(annotation) }
        for (page, annotation) in links { page.addAnnotation(annotation) }
    }

    @concurrent
    static func redactedCopy(of source: Data, pages: [String], regions: [Region], style: Redaction,
                             searchable: Bool = false, resolution: PDFRedactedCopy.Resolution = .dpi300) async throws -> Data {
        guard !regions.isEmpty, regions.count <= 10_000, Set(pages).count == pages.count,
              let pdf = try? PDFDocumentRef(data: source), !pdf.isEncrypted, pdf.numberOfPages == pages.count else {
            throw ReaderFailure.unsupportedPDFEdit
        }
        let indices = Dictionary(uniqueKeysWithValues: pages.enumerated().map { ($1, $0 + 1) })
        var rects = [Int: [CGRect]]()
        for region in regions {
            guard let number = indices[region.pageID], let page = pdf.page(at: number) else {
                throw ReaderFailure.unsupportedPDFEdit
            }
            let crop = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
            rects[number, default: []].append(try region.clipped(to: crop))
        }
        let copy = try PDFRedactedCopy(source: source, pageCount: pages.count, regions: rects,
                                       style: style == .blackout ? .blackout : .erase, resolution: resolution)
        guard searchable else { return copy.data }
        let masks = Dictionary(uniqueKeysWithValues: copy.masks.map { ($0.key - 1, $0.value) })
        return try reRecognizeRedactedPages(copy.data, pages: pages, masks: masks)
    }

    private static func reRecognizeRedactedPages(_ pixels: Data, pages: [String], masks: [Int: [CGRect]]) throws -> Data {
        // The recognizer receives only the new, already masked raster pages.
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Redacted.pdf")
        try pixels.write(to: file, options: .atomic)
        let profile = ReaderPDFRecognition.profile(for: [])
        var recognized: [Int: [ReaderPDFRecognizedLine]] = [:]
        for (index, id) in pages.enumerated() {
            try Task.checkCancellation()
            let target = ReaderPDFRecognitionTarget(pageID: id, index: index, region: nil)
            let regions = masks[index, default: []]
            let lines = try ReaderPDFRecognition.recognize(source: file, target: target, profile: profile)
                .filter { line in !regions.contains { $0.intersects(line.bounds) } }
            if !lines.isEmpty { recognized[index] = lines }
        }
        guard !recognized.isEmpty else { return pixels }
        let bytes = try ReaderPDFTextLayer.write(into: pixels, lines: recognized)
        guard (try? PDFDocumentRef(data: bytes).numberOfPages) == pages.count else { throw ReaderFailure.unsupportedPDFEdit }
        return bytes
    }
}
