@_spi(PDFRendering) import PDFCore
import Foundation
#if os(macOS)
import AppKit
typealias ReaderPrintAnchorView = NSView
#else
import UIKit
typealias ReaderPrintAnchorView = UIView
#endif

@MainActor protocol ReaderPrintSource: AnyObject {
    var pageCount: Int { get }
    var isLocked: Bool { get }
    var isEncrypted: Bool { get }
    var allowsPrinting: Bool { get }
    var printDPI: CGFloat { get }
    func printRepresentation() throws -> Data
    func printPage(at index: Int) -> PDFPageRef?
    func drawPrintAnnotations(at index: Int, in context: CGContext) throws
}

extension PDFDocument: ReaderPrintSource {
    var printDPI: CGFloat { protectedPrintDPI((try? serialized()) ?? Data(), matching: documentRef) }
    func printRepresentation() throws -> Data { try serialized() }
    func printPage(at index: Int) -> PDFPageRef? { documentRef?.page(at: index + 1) }
    func drawPrintAnnotations(at index: Int, in context: CGContext) throws {
        try validatePrintBody(at: index)
    }
}

@MainActor
final class ReaderPDFPrintJob: NSObject {
    private enum Output { case vector, bitmap }

    let url: URL
    private let directory: URL
    private let title: String
    private var completion: (@MainActor (Error?) -> Void)?
    #if os(macOS)
    private var printSheet: PDFPrintSheet?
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

    static func canPrint(_ document: any ReaderPrintSource) -> Bool { output(for: document) != nil }

    private static func output(for document: any ReaderPrintSource) -> Output? {
        guard !document.isLocked, document.allowsPrinting, document.pageCount > 0 else { return nil }
        if !document.isEncrypted { return .vector }
        return .bitmap
    }

    init(title: String) throws {
        self.title = title
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        url = directory.appending(path: "Print.pdf")
        super.init()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func prepare(_ document: any ReaderPrintSource) async throws {
        guard let output = Self.output(for: document) else {
            throw ReaderFailure.storage(String(appLocalized: "This PDF does not allow printing."))
        }
        switch output {
        case .vector:
            let data = try document.printRepresentation()
            try await Self.writeVector(data, to: url)
        case .bitmap:
            try await writeBitmaps(document, dpi: document.printDPI)
        }
        try Task.checkCancellation()
        guard try PDFDocumentRef(data: Data(contentsOf: url, options: .mappedIfSafe)).numberOfPages == document.pageCount else { throw Self.preparationError }
    }

    @concurrent
    private static func writeVector(_ data: Data, to url: URL) async throws {
        let pages = try PDFPrintPages(data)
        try pages.write(to: url)
    }

    private func writeBitmaps(_ document: any ReaderPrintSource, dpi: CGFloat) async throws {
        guard let consumer = CGDataConsumer(url: url as CFURL),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else { throw Self.preparationError }
        defer { output.closePDF() }
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let source = document.printPage(at: index) else { throw Self.preparationError }
                var paper = CGRect(origin: .zero, size: try PageGeometry(source).size)
                let printable = try PDFPrintPages.raster(source, dpi: dpi) { context in
                    try document.drawPrintAnnotations(at: index, in: context)
                }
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

    func present(from view: ReaderPrintAnchorView, completion: @escaping @MainActor (Error?) -> Void) throws {
        guard view.window != nil else { throw Self.preparationError }
        self.completion = completion
        #if os(macOS)
        guard let window = view.window, let info = NSPrintInfo.shared.copy() as? NSPrintInfo else {
            throw Self.preparationError
        }
        let pages = try PDFPrintPages(Data(contentsOf: url, options: .mappedIfSafe))
        let sheet = PDFPrintSheet(pages, size: info.paperSize)
        printSheet = sheet
        let operation = NSPrintOperation(view: sheet, printInfo: info)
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
        job.printSheet = nil
        job.finish(nil)
    }
    #endif

    private func finish(_ error: Error?) {
        let callback = completion
        completion = nil
        callback?(error)
    }
}
