import PDFKit
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class ReaderPDFPrintJob: NSObject {
    private enum Output { case vector, bitmap(dpi: CGFloat) }

    let url: URL
    private let directory: URL
    private let title: String
    private var completion: (@MainActor (Error?) -> Void)?
    #if os(macOS)
    private var printDocument: PDFDocument?
    #else
    private static var showingPrintPanel = false
    #endif

    static var isAvailable: Bool {
        #if os(macOS)
        true
        #else
        UIPrintInteractionController.isPrintingAvailable
        #endif
    }

    static func canPrint(_ document: PDFDocument) -> Bool { output(for: document) != nil }

    private static func output(for document: PDFDocument) -> Output? {
        guard !document.isLocked, document.allowsPrinting, document.pageCount > 0 else { return nil }
        if !document.isEncrypted { return .vector }
        // PDFKit and Core Graphics can report high-quality printing for PDFs restricted to low resolution.
        return .bitmap(dpi: document.permissionsStatus == .owner ? 300 : 150)
    }

    init(title: String) throws {
        self.title = title
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        url = directory.appending(path: "Print.pdf")
        super.init()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func prepare(_ document: PDFDocument) async throws {
        guard let output = Self.output(for: document) else {
            throw ReaderFailure.storage(String(appLocalized: "This PDF does not allow printing."))
        }
        switch output {
        case .vector:
            try writeVector(document)
        case .bitmap(let dpi):
            try await writeBitmaps(document, dpi: dpi)
        }
        try Task.checkCancellation()
        guard PDFDocument(url: url)?.pageCount == document.pageCount else { throw Self.preparationError }
    }

    private func writeVector(_ document: PDFDocument) throws {
        let sourceURL = directory.appending(path: "Source.pdf")
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        var printable = document
        if (0..<document.pageCount).contains(where: { index in
            document.page(at: index)?.annotations.contains { !$0.shouldPrint } == true
        }) {
            guard document.write(to: sourceURL), let copy = PDFDocument(url: sourceURL), copy.pageCount == document.pageCount
            else { throw Self.preparationError }
            for index in 0..<copy.pageCount {
                guard let page = copy.page(at: index) else { throw Self.preparationError }
                for annotation in page.annotations where !annotation.shouldPrint { page.removeAnnotation(annotation) }
            }
            printable = copy
        }
        guard printable.write(to: url, withOptions: [.burnInAnnotationsOption: true]) else {
            throw Self.preparationError
        }
    }

    private func writeBitmaps(_ document: PDFDocument, dpi: CGFloat) async throws {
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw Self.preparationError }
        defer { output.closePDF() }
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = document.page(at: index), let source = page.pageRef else { throw Self.preparationError }
                let crop = source.getBoxRect(.cropBox)
                let rotated = source.rotationAngle % 180 != 0
                let size = rotated ? CGSize(width: crop.height, height: crop.width) : crop.size
                guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
                    throw Self.preparationError
                }
                let scale = min(dpi / 72, 4096 / max(size.width, size.height))
                let width = Int(max(1, (size.width * scale).rounded(.down)))
                let height = Int(max(1, (size.height * scale).rounded(.down)))
                guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { throw Self.preparationError }
                let pixelBounds = CGRect(x: 0, y: 0, width: width, height: height)
                bitmap.setFillColor(gray: 1, alpha: 1)
                bitmap.fill(pixelBounds)
                var paper = CGRect(origin: .zero, size: size)
                // The PDF drawing transform may center a smaller page instead of enlarging it.
                bitmap.scaleBy(x: CGFloat(width) / paper.width, y: CGFloat(height) / paper.height)
                bitmap.saveGState()
                bitmap.concatenate(source.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true))
                bitmap.clip(to: crop)
                bitmap.drawPDFPage(source)
                bitmap.restoreGState()
                // PDFKit applies the crop origin and page rotation when drawing an annotation.
                for annotation in page.annotations where annotation.shouldPrint {
                    bitmap.saveGState()
                    annotation.draw(with: .cropBox, in: bitmap)
                    bitmap.restoreGState()
                }
                guard let printable = bitmap.makeImage() else { throw Self.preparationError }
                let mediaBox = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
                output.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
                output.draw(printable, in: paper)
                output.endPDFPage()
            }
            await Task.yield()
        }
    }

    private static var preparationError: ReaderFailure {
        .storage(String(appLocalized: "Could not prepare this PDF for printing."))
    }

    func present(from view: PDFView, completion: @escaping @MainActor (Error?) -> Void) throws {
        guard view.window != nil else { throw Self.preparationError }
        self.completion = completion
        #if os(macOS)
        guard let window = view.window, let document = PDFDocument(url: url),
              let operation = document.printOperation(for: NSPrintInfo.shared, scalingMode: .pageScaleDownToFit,
                                                      autoRotate: true) else { throw Self.preparationError }
        printDocument = document
        operation.jobTitle = title
        operation.printPanel.options.insert(.showsPageRange)
        operation.runModal(for: window, delegate: self, didRun: #selector(printDidRun(_:success:contextInfo:)),
                           contextInfo: Unmanaged.passRetained(self).toOpaque())
        #else
        guard Self.isAvailable else { throw Self.preparationError }
        guard !Self.showingPrintPanel else {
            throw ReaderFailure.storage(String(appLocalized: "Close the open print panel before starting another print job."))
        }
        Self.showingPrintPanel = true
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = title
        info.outputType = .general
        controller.printInfo = info
        controller.printingItem = url as NSURL
        let anchor = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        if !controller.present(from: anchor, in: view, animated: true, completionHandler: { [self] controller, _, error in
            Self.showingPrintPanel = false
            controller.printingItem = nil
            finish(error)
        }) {
            Self.showingPrintPanel = false
            controller.printingItem = nil
            throw Self.preparationError
        }
        #endif
    }

    #if os(macOS)
    @objc private func printDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer) {
        let job = Unmanaged<ReaderPDFPrintJob>.fromOpaque(contextInfo).takeRetainedValue()
        job.printDocument = nil
        job.finish(nil)
    }
    #endif

    private func finish(_ error: Error?) {
        let callback = completion
        completion = nil
        callback?(error)
    }
}
