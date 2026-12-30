import Foundation
import CoreGraphics
import GraphicsCore

@_spi(PDFRendering) extension PDFPrintPages {
    public var sizes: [CGSize] { pageSizes.map(\.platform) }

    public convenience init(_ data: Data, sizes expected: [CGSize]?) throws {
        try self.init(data, pageSizes: expected?.map(Size2D.init))
    }

    public func draw(_ index: Int, in paper: CGRect, context: CGContext,
                     scalingMode: PDFPrintScalingMode = .pageScaleDownToFit, autoRotate: Bool = true) {
        try? render(index, in: Rect2D(paper), context: context, scalingMode: scalingMode, autoRotate: autoRotate)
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
              let pages = try? (isEncrypted ? PDFPrintPages(protected: self) : PDFPrintPages(serialized())),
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
        range.pointee = NSRange(location: 1, length: pages.pageSizes.count)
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
