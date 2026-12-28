@_spi(PDFRendering) import PDFCore
import SwiftUI

extension ViewerRevision {
    func preparePrint() async throws -> sending PrintPages {
        try await PrintPages(printSource(), sizes: sizes)
    }

    /// The spooler receives drawn pages only. Protected documents are
    /// rasterized by MVG, never forwarded as unlocked vector documents.
    func printSource() async throws -> Data {
        guard reader.allowsPrinting else { throw PDFUnsupported("printing denied") }
        if editor != nil { return try vectorPrintSource(copy.data) }
        let buffer = NSMutableData()
        guard let consumer = CGDataConsumer(data: buffer),
              let output = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw PDFUnsupported("print destination")
        }
        var closed = false
        defer { if !closed { output.closePDF() } }
        for (index, size) in sizes.enumerated() {
            try Task.checkCancellation()
            let scale = min(150 / 72, 4096 / max(size.width, size.height))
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

final class PrintPages {
    private let lock = NSLock()
    private let document: CGPDFDocument
    let sizes: [CGSize]

    init(_ data: Data, sizes: [CGSize]) throws {
        let source = try openReadingSource(data, password: nil)
        guard source.allowsPrinting, !source.isEncrypted, source.numberOfPages == sizes.count else {
            throw PDFUnsupported("invalid print job")
        }
        for (i, size) in sizes.enumerated() {
            try Task.checkCancellation()
            guard let page = source.page(at: i + 1) else { throw PDFUnsupported("print page") }
            let actual = try PageGeometry(page).size
            guard abs(actual.width - size.width) < 0.01, abs(actual.height - size.height) < 0.01 else {
                throw PDFUnsupported("print dimensions")
            }
        }
        document = source
        self.sizes = sizes
    }

    /// Replay vector operators into the system print context in bottom-left coordinates.
    func draw(_ index: Int, in paper: CGRect, context: CGContext) {
        // UIKit may call the page renderer off the main actor.
        lock.lock()
        defer { lock.unlock() }
        guard sizes.indices.contains(index), let page = document.page(at: index + 1), !paper.isEmpty else { return }
        let size = sizes[index]
        let rotate = (size.width > size.height) != (paper.width > paper.height)
        let width = rotate ? paper.height : paper.width
        let height = rotate ? paper.width : paper.height
        let scale = min(1, width / size.width, height / size.height)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: paper.midX, y: paper.midY)
        if rotate { context.rotate(by: .pi / 2) }
        context.scaleBy(x: scale, y: scale)
        let rect = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        context.clip(to: rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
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

@MainActor final class PrintSheet: NSView {
    let pages: PrintPages
    private var completion: CheckedContinuation<Void, Never>?

    init(_ pages: PrintPages, size: CGSize) {
        self.pages = pages
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { nil }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: pages.sizes.count)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        guard let info = NSPrintOperation.current?.printInfo else { return bounds }
        return CGRect(x: 0, y: 0, width: max(1, info.paperSize.width - info.leftMargin - info.rightMargin),
                      height: max(1, info.paperSize.height - info.topMargin - info.bottomMargin))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let page = NSPrintOperation.current?.currentPage, let context = NSGraphicsContext.current?.cgContext else { return }
        pages.draw(page - 1, in: rectForPage(page), context: context)
    }

    func run(_ operation: NSPrintOperation, window: NSWindow) async {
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

extension PrintAnchor {
    func present(_ pages: PrintPages, title: String) async throws {
        guard let window, let info = NSPrintInfo.shared.copy() as? NSPrintInfo else {
            throw PDFUnsupported("print window")
        }
        let sheet = PrintSheet(pages, size: info.paperSize)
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
    func present(_ pages: PrintPages, title: String) async throws {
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
    var pages: PrintPages?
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
