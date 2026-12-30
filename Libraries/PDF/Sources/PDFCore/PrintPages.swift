import CoreGraphics
import Foundation

public enum PDFPrintScalingMode: Int, Sendable {
    case pageScaleNone = 0
    case pageScaleToFit = 1
    case pageScaleDownToFit = 2
}

@_spi(PDFRendering) public final class PDFPrintPages {
    private let lock = NSLock()
    // Keep the original vector stream until CGContext needs to replay it.
    // Page discovery and output validation use the object store.
    private var document: CGPDFDocument?
    private var vectorData: Data?
    public let sizes: [CGSize]
    private let protectedDPI: CGFloat?

    fileprivate init(protected source: PDFDocument) throws {
        guard source.isEncrypted, source.allowsPrinting, !source.isLocked, let pdf = source.renderingDocument else {
            throw PDFUnsupported("printing denied")
        }
        var sizes = [CGSize]()
        for index in 0..<source.pageCount {
            try Task.checkCancellation()
            try source.validatePrintBody(at: index)
            sizes.append(try PageGeometry(require(pdf.page(at: index + 1))).size)
        }
        self.sizes = sizes
        document = pdf
        protectedDPI = protectedPrintDPI(try source.serialized(), matching: pdf)
    }

    /// The overlay receives upright, cropped paper coordinates.
    public static func raster(_ page: CGPDFPage, dpi: CGFloat,
                              overlay: (CGContext) throws -> Void) throws -> CGImage {
        guard let document = page.document, document.isUnlocked, document.allowsPrinting,
              dpi == 150 || dpi == 300 else { throw PDFUnsupported("printing denied") }
        let geometry = try PageGeometry(page)
        let size = geometry.size
        let scale = min(dpi / 72, 4096 / max(size.width, size.height))
        let width = max(1, Int(size.width * scale)), height = max(1, Int(size.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw PDFUnsupported("print bitmap") }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        context.saveGState()
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        if let draw = PDFPageDrawing.current {
            context.concatenate(geometry.userToPage)
            context.clip(to: geometry.userBounds)
            try draw(page, .cropBox, .print, context)
        } else {
            // Keep protected pages in the permission-limited bitmap. Never
            // create an unencrypted PDF as an intermediate print source.
            let program = try PageProgram(page: page, geometry: geometry, cache: PageFontCache(), annotations: .print)
            var ramps = RedactionRamps()
            _ = try program.writeRedacted(to: context, masks: [], style: .erase, ramps: &ramps, bitmap: true)
        }
        context.restoreGState()
        try overlay(context)
        return try require(context.makeImage(), "print image")
    }

    public init(_ data: Data, sizes expected: [CGSize]? = nil) throws {
        let source = try PDFDocumentRef(data: data)
        guard expected == nil || source.numberOfPages == expected?.count else {
            throw PDFUnsupported("invalid print job")
        }
        var sizes = [CGSize]()
        for i in 0..<source.numberOfPages {
            try Task.checkCancellation()
            guard let page = source.page(at: i + 1) else { throw PDFUnsupported("print page") }
            let actual = try PageGeometry(page).size
            if let size = expected?[i], !(abs(actual.width - size.width) < 0.01 && abs(actual.height - size.height) < 0.01) {
                throw PDFUnsupported("print dimensions")
            }
            sizes.append(actual)
        }
        vectorData = try source.catalog.value.dictionary?["OCProperties"] == nil ? data : vectorPrintSource(data)
        protectedDPI = nil
        self.sizes = sizes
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
        guard result.numberOfPages == sizes.count else {
            throw PDFUnsupported("incomplete print job")
        }
        for (index, size) in sizes.enumerated() {
            try Task.checkCancellation()
            let page = try require(result.page(at: index + 1))
            let actual = page.getBoxRect(.mediaBox)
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
        guard let output = CGContext(url as CFURL, mediaBox: nil, nil) else {
            throw PDFUnsupported("print destination")
        }
        defer { output.closePDF() }
        for (index, size) in sizes.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                var paper = CGRect(origin: .zero, size: size)
                let box = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
                output.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                defer { output.endPDFPage() }
                try render(index, in: paper, context: output, scalingMode: .pageScaleNone, autoRotate: false)
            }
        }
    }

    public func draw(_ index: Int, in paper: CGRect, context: CGContext,
                     scalingMode: PDFPrintScalingMode = .pageScaleDownToFit, autoRotate: Bool = true) {
        try? render(index, in: paper, context: context, scalingMode: scalingMode, autoRotate: autoRotate)
    }

    private func render(_ index: Int, in paper: CGRect, context: CGContext,
                        scalingMode: PDFPrintScalingMode, autoRotate: Bool) throws {
        // UIKit may call the page renderer off the main actor.
        lock.lock()
        defer { lock.unlock() }
        if let vectorData {
            document = try PDFEditingDocument.open(vectorData)
            self.vectorData = nil
        }
        guard sizes.indices.contains(index), let page = document?.page(at: index + 1), !paper.isEmpty else {
            throw PDFUnsupported("print page")
        }
        let size = sizes[index]
        let rotate = autoRotate && ((size.width > size.height) != (paper.width > paper.height))
        let width = rotate ? paper.height : paper.width
        let height = rotate ? paper.width : paper.height
        let fit = min(width / size.width, height / size.height)
        let scale: CGFloat = switch scalingMode {
        case .pageScaleNone: 1
        case .pageScaleToFit: fit
        case .pageScaleDownToFit: min(1, fit)
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: paper)
        context.translateBy(x: paper.midX, y: paper.midY)
        if rotate { context.rotate(by: .pi / 2) }
        context.scaleBy(x: scale, y: scale)
        let rect = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        context.clip(to: rect)
        if let protectedDPI {
            let image = try Self.raster(page, dpi: protectedDPI, overlay: { _ in })
            context.draw(image, in: rect)
            return
        }
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        // Replay the flattened vector page into the printer's graphics context.
        context.drawPDFPage(page)
    }
}

extension PDFDocument {
    /// Printable appearances are part of the protected bitmap. They never
    /// need a separate, unencrypted revision or a second overlay pass.
    @_spi(PDFRendering) public func validatePrintBody(at index: Int) throws {
        guard allowsPrinting, isEncrypted, let page = page(at: index)?.renderingPage else {
            throw PDFUnsupported("printing denied")
        }
        _ = try PageGeometry(page)
    }
}

#if os(macOS)
import AppKit

extension PDFDocument {
    /// Capture pending annotations now so the panel cannot observe later edits.
    /// Protected pages are rasterized on demand at the permitted print quality.
    @MainActor public func printOperation(for printInfo: NSPrintInfo?, scalingMode: PDFPrintScalingMode,
                                          autoRotate: Bool) -> NSPrintOperation? {
        guard allowsPrinting,
              let pages = try? (isEncrypted ? PDFPrintPages(protected: self) : PDFPrintPages(vectorPrintSource(serialized()))),
              let info = (printInfo ?? NSPrintInfo.shared).copy() as? NSPrintInfo else { return nil }
        let sheet = PDFPrintSheet(pages, size: info.paperSize, scalingMode: scalingMode, autoRotate: autoRotate)
        return NSPrintOperation(view: sheet, printInfo: info)
    }
}

@_spi(PDFRendering) @MainActor public final class PDFPrintSheet: NSView {
    let pages: PDFPrintPages
    private let scalingMode: PDFPrintScalingMode
    private let autoRotate: Bool
    private var completion: CheckedContinuation<Void, Never>?

    public init(_ pages: PDFPrintPages, size: CGSize,
                scalingMode: PDFPrintScalingMode = .pageScaleDownToFit, autoRotate: Bool = true) {
        self.scalingMode = scalingMode
        self.autoRotate = autoRotate
        self.pages = pages
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    public required init?(coder: NSCoder) { nil }

    public override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: pages.sizes.count)
        return true
    }

    public override func rectForPage(_ page: Int) -> NSRect {
        guard let info = NSPrintOperation.current?.printInfo else { return bounds }
        return CGRect(x: 0, y: 0, width: max(1, info.paperSize.width - info.leftMargin - info.rightMargin),
                      height: max(1, info.paperSize.height - info.topMargin - info.bottomMargin))
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let page = NSPrintOperation.current?.currentPage, let context = NSGraphicsContext.current?.cgContext else { return }
        pages.draw(page - 1, in: rectForPage(page), context: context,
                   scalingMode: scalingMode, autoRotate: autoRotate)
    }

    public func run(_ operation: NSPrintOperation, window: NSWindow) async {
        await withCheckedContinuation { continuation in
            completion = continuation
            operation.runModal(for: window, delegate: self, didRun: #selector(done(_:success:contextInfo:)), contextInfo: nil)
        }
    }

    @objc private func done(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        completion?.resume()
        completion = nil
    }
}
#endif
