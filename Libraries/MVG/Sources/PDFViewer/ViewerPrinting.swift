@_spi(PDFRendering) import PDFCore
import SwiftUI

extension ViewerRevision {
    func preparePrint() async throws -> sending PDFPrintPages {
        try await PDFPrintPages(printSource(), sizes: sizes)
    }

    /// The spooler receives drawn pages only. Protected documents are
    /// rasterized by MVG, never forwarded as unlocked vector documents.
    func printSource() async throws -> Data {
        guard reader.allowsPrinting else { throw PDFUnsupported("printing denied") }
        // A read-only library preview can still carry ordinary vector pages.
        // Keep restricted forms and action dictionaries out of the print source.
        if editor != nil || (!reader.isEncrypted && (try? PDFEditingDocument(data: copy.data)) != nil) {
            return try vectorPrintSource(copy.data)
        }
        let dpi: CGFloat = reader.isEncrypted ? protectedPrintDPI(copy.data) : 300
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PDFUnsupported("print destination")
        }
        var closed = false
        defer { if !closed { output.closePDF() } }
        for (index, size) in sizes.enumerated() {
            try Task.checkCancellation()
            let scale = min(dpi / 72, 4096 / max(size.width, size.height))
            let bitmap = try await image(index + 1, width: size.width * scale, annotations: .print)
            var paper = CGRect(origin: .zero, size: size)
            let box = Data(bytes: &paper, count: MemoryLayout<CGRect>.size)
            output.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
            output.draw(bitmap, in: paper)
            output.endPDFPage()
            guard buffer.length <= 256 << 20 else { throw PDFUnsupported("print job size") }
        }
        output.closePDF()
        closed = true
        return buffer as Data
    }
}

#if os(macOS)
import AppKit

struct PrintFocus: View, Equatable {
    let key: WritableKeyPath<FocusedValues, (@MainActor () -> Void)?>
    let owner: UUID
    let revision: UUID
    let action: @MainActor () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.revision == rhs.revision
    }

    var body: some View {
        Color.clear.allowsHitTesting(false).accessibilityHidden(true)
            .focusedSceneValue(key, action)
    }
}

@MainActor final class PrintAnchor: NSView {}
struct PrintAnchorView: NSViewRepresentable {
    let anchor: PrintAnchor
    func makeNSView(context: Context) -> PrintAnchor { anchor }
    func updateNSView(_ view: PrintAnchor, context: Context) {}
}

extension PrintAnchor {
    func present(_ pages: PDFPrintPages, title: String) async throws {
        guard let window, let info = NSPrintInfo.shared.copy() as? NSPrintInfo else {
            throw PDFUnsupported("print window")
        }
        let sheet = PDFPrintSheet(pages, size: info.paperSize)
        let operation = NSPrintOperation(view: sheet, printInfo: info)
        operation.jobTitle = title
        operation.printPanel.options.insert(.showsPageRange)
        await sheet.run(operation, window: window)
    }
}
#else
import UIKit

@MainActor final class PrintAnchor: UIView {
    private static var active = false
    func present(_ pages: PDFPrintPages, title: String) async throws {
        guard window != nil, UIPrintInteractionController.isPrintingAvailable, !Self.active else {
            throw PDFUnsupported("printing unavailable")
        }
        let controller = UIPrintInteractionController.shared
        guard controller.printPageRenderer == nil, controller.printingItem == nil,
              controller.printingItems == nil, controller.printFormatter == nil else {
            throw PDFUnsupported("print panel in use")
        }
        Self.active = true
        defer {
            controller.printPageRenderer = nil
            Self.active = false
        }
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = title
        info.outputType = .general
        controller.printInfo = info
        let renderer = PrintSheet()
        renderer.pages = pages
        controller.printPageRenderer = renderer
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if !controller.present(from: bounds, in: self, animated: true, completionHandler: { _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }) {
                continuation.resume(throwing: PDFUnsupported("print panel"))
            }
        }
    }
}

struct PrintAnchorView: UIViewRepresentable {
    let anchor: PrintAnchor
    func makeUIView(context: Context) -> PrintAnchor { anchor }
    func updateUIView(_ view: PrintAnchor, context: Context) {}
}

private final class PrintSheet: UIPrintPageRenderer {
    var pages: PDFPrintPages?
    override var numberOfPages: Int { pages?.sizes.count ?? 0 }
    override func drawContentForPage(at pageIndex: Int, in contentRect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.translateBy(x: contentRect.minX, y: contentRect.maxY)
        context.scaleBy(x: 1, y: -1)
        pages?.draw(pageIndex, in: CGRect(origin: .zero, size: contentRect.size), context: context)
        context.restoreGState()
    }
}
#endif
