@_spi(Rendering) import GraphicsCore
import Foundation
import PDFObjectStore

public enum PDFPrintScalingMode: Int, Sendable {
    case pageScaleNone = 0
    case pageScaleToFit = 1
    case pageScaleDownToFit = 2
}

@_spi(PDFRendering) public final class PDFPrintPages {
    private let lock = NSLock()
    private let document: PDFDocumentRef
    private let fonts = PageFontCache()
    public let pageSizes: [Size2D]
    private let protectedDPI: Double?

    init(protected source: PDFDocument) throws {
        guard source.isEncrypted, source.allowsPrinting, !source.isLocked, let pdf = source.documentRef else {
            throw PDFUnsupported("printing denied")
        }
        var sizes = [Size2D]()
        for index in 0..<source.pageCount {
            try Task.checkCancellation()
            try source.validatePrintBody(at: index)
            sizes.append(try PageGeometry(require(pdf.page(at: index + 1))).pageSize)
        }
        self.pageSizes = sizes
        document = pdf
        protectedDPI = protectedPrintDPI(pdf.catalog.store.source, matching: pdf)
    }

    /// Printable appearances are composited into the same restricted raster.
    public static func raster(_ page: PDFPageRef, dpi: Double) throws -> RasterPixels {
        guard dpi == 150 || dpi == 300 else { throw PDFUnsupported("printing denied") }
        let store = page.document.catalog.store
        if let security = store.authenticatedProtection {
            guard PDFAccessPermissions(protection: security).includes(.allowsLowQualityPrinting),
                  dpi <= protectedPrintDPI(store.source, matching: page.document)
            else { throw PDFUnsupported("printing denied") }
        }
        let geometry = try PageGeometry(page)
        let size = geometry.pageSize
        let scale = min(dpi / 72, 4096 / max(size.width, size.height))
        let width = max(1, Int(size.width * scale)), height = max(1, Int(size.height * scale))
        return try PDFPageRaster(geometry, annotations: .print, columns: width, rows: height,
                                 x: 0, y: 0, width: width, height: height).render(page)
    }

    public init(_ data: Data, pageSizes expected: [Size2D]? = nil) throws {
        let source = try PDFDocumentRef(data: data)
        guard expected == nil || source.numberOfPages == expected?.count else {
            throw PDFUnsupported("invalid print job")
        }
        var sizes = [Size2D]()
        for i in 0..<source.numberOfPages {
            try Task.checkCancellation()
            guard let page = source.page(at: i + 1) else { throw PDFUnsupported("print page") }
            let actual = try PageGeometry(page).pageSize
            if let size = expected?[i], !(abs(actual.width - size.width) < 0.01 && abs(actual.height - size.height) < 0.01) {
                throw PDFUnsupported("print dimensions")
            }
            sizes.append(actual)
        }
        let flattened = try vectorPrintSource(data)
        document = flattened == data ? source : try PDFDocumentRef(data: flattened)
        protectedDPI = nil
        self.pageSizes = sizes
    }

    /// Emit only printed marks. The source may contain an incremental history
    /// or non-printing annotations and must never be sent directly to the spooler.
    public func write(to url: URL) throws {
        guard url.isFileURL else { throw PDFUnsupported("print destination") }
        try Task.checkCancellation()
        let manager = FileManager.default
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: url, create: true)
        defer { try? manager.removeItem(at: directory) }
        let staged = directory.appendingPathComponent("Print.pdf")
        try render(to: staged)
        try Task.checkCancellation()
        let result = try PDFDocumentRef(data: Data(contentsOf: staged, options: .mappedIfSafe))
        guard result.numberOfPages == pageSizes.count else {
            throw PDFUnsupported("incomplete print job")
        }
        for (index, size) in pageSizes.enumerated() {
            try Task.checkCancellation()
            let page = try require(result.page(at: index + 1))
            let actual = page.bounds2D(.mediaBox)
            guard abs(size.width - actual.width) < 0.01, abs(size.height - actual.height) < 0.01 else {
                throw PDFUnsupported("print dimensions")
            }
        }
        try Task.checkCancellation()
        if manager.fileExists(atPath: url.path) {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw PDFUnsupported("print destination")
            }
            _ = try manager.replaceItemAt(url, withItemAt: staged)
        } else {
            try manager.moveItem(at: staged, to: url)
        }
    }

    private func render(to url: URL) throws {
        guard protectedDPI == nil else { throw PDFUnsupported("protected vector job") }
        lock.lock()
        defer { lock.unlock() }
        let sheets = try pageSizes.enumerated().map { index, size in
            try Task.checkCancellation()
            let page = try require(document.page(at: index + 1))
            let geometry = try PageGeometry(page)
            let t = geometry.pageTransform.concatenating(
                Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: size.height))
            let matrix = try [t.a, t.b, t.c, t.d, t.tx, t.ty].map(numberString).joined(separator: " ")
            let box = try "[0 0 \(numberString(size.width)) \(numberString(size.height))]"
            // A path-only stream with no name operands cannot invoke any
            // named resources. Keep defaults when decoding is unavailable.
            let named = (try? page.dictionary.pageContent().contains(0x2f)) ?? true
            return (page: try require(page.dictionary.reference), box: box, transform: matrix, named: named)
        }
        do {
            let bytes = try document.catalog.store.printCopy(sheets)
            try bytes.write(to: url)
            return
        } catch PDFObjectError.unsupported {
            // Unsafe cross-links cannot be transferred to the spool file.
        }
        // Produce a fresh page graph containing only printed artwork. Keep
        // searchable text in the upright coordinate system of the new sheets.
        let artwork = try PDFRedactedCopy.resolvedLayers(document, pages: 1...pageSizes.count, annotations: .print)
        var lines = [Int: [PDFOCRLine]]()
        let reader = PDFReadingSnapshot(reference: document)
        for number in 1...pageSizes.count {
            try Task.checkCancellation()
            let geometry = try reader.geometry(number)
            let toPaper = geometry.pageTransform.concatenating(
                Affine2D(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: geometry.pageSize.height))
            let text = try reader.text(number)
            let fragments = try text.lines(geometry: geometry)
            if !fragments.isEmpty {
                lines[number] = fragments.map { line in
                    let box = line.bounds
                    let baseline = box.minY + box.height * 0.2
                    return PDFOCRLine(text: line.text, start: Point2D(x: box.minX, y: baseline).applying(toPaper),
                                      end: Point2D(x: box.maxX, y: baseline).applying(toPaper), height: box.height)
                }
            }
        }
        let bytes = try lines.isEmpty ? artwork : PDFOCRTextLayer.write(into: artwork, pages: lines)
        try bytes.write(to: url)
    }

    private static func replay(_ page: PDFPageRef, geometry: PageGeometry, cache: PageFontCache,
                               in context: any PDFReplayTarget) throws {
        let program = try PageProgram(source: .stored(page), geometry: geometry, cache: cache, annotations: .print, redactionCuts: [])
        try program.writeRedacted(to: context, masks: [], style: .erase)
    }

    func render(_ index: Int, in paper: Rect2D, context: any PDFReplayTarget,
                        scalingMode: PDFPrintScalingMode, autoRotate: Bool) throws {
        // UIKit may call the page renderer off the main actor.
        lock.lock()
        defer { lock.unlock() }
        guard pageSizes.indices.contains(index), let page = document.page(at: index + 1), !paper.isEmpty else {
            throw PDFUnsupported("print page")
        }
        let size = pageSizes[index]
        let rotate = autoRotate && ((size.width > size.height) != (paper.width > paper.height))
        let width = rotate ? paper.height : paper.width
        let height = rotate ? paper.width : paper.height
        let fit = min(width / size.width, height / size.height)
        let scale: Double = switch scalingMode {
        case .pageScaleNone: 1
        case .pageScaleToFit: fit
        case .pageScaleDownToFit: min(1, fit)
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: paper)
        let placement = rotate
            ? Affine2D(a: 0, b: scale, c: -scale, d: 0, tx: paper.midX, ty: paper.midY)
            : Affine2D(a: scale, b: 0, c: 0, d: scale, tx: paper.midX, ty: paper.midY)
        context.concatenate(try Geometry64.checked(placement))
        let rect = Rect2D(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        context.clip(to: rect)
        if let protectedDPI {
            let pixels = try Self.raster(page, dpi: protectedDPI)
            try context.paintPixels(pixels, in: rect, interpolate: true)
            return
        }
        context.concatenate(Affine2D(a: 1, b: 0, c: 0, d: -1, tx: rect.minX, ty: rect.maxY))
        try Self.replay(page, geometry: PageGeometry(page), cache: fonts, in: context)
    }
}

extension PDFDocument {
    /// Printable appearances are part of the protected bitmap. They never
    /// need a separate, unencrypted revision or a second overlay pass.
    @_spi(PDFRendering) public func validatePrintBody(at index: Int) throws {
        guard allowsPrinting, isEncrypted, let page = documentRef?.page(at: index + 1) else {
            throw PDFUnsupported("printing denied")
        }
        _ = try PageGeometry(page)
    }
}
