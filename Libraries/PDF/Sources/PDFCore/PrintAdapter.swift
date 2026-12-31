#if os(macOS)
import AppKit
import GraphicsCore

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

@MainActor private final class PDFPrintSheet: NSView {
    let pages: PDFPrintPages
    private let scalingMode: PDFPrintScalingMode
    private let autoRotate: Bool

    init(_ pages: PDFPrintPages, size: CGSize,
                scalingMode: PDFPrintScalingMode = .pageScaleDownToFit, autoRotate: Bool = true) {
        self.scalingMode = scalingMode
        self.autoRotate = autoRotate
        self.pages = pages
        super.init(frame: CGRect(origin: .zero, size: size))
    }

    required init?(coder: NSCoder) { nil }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: pages.pageSizes.count)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        guard let info = NSPrintOperation.current?.printInfo else { return bounds }
        return CGRect(x: 0, y: 0, width: max(1, info.paperSize.width - info.leftMargin - info.rightMargin),
                      height: max(1, info.paperSize.height - info.topMargin - info.bottomMargin))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let page = NSPrintOperation.current?.currentPage, let context = NSGraphicsContext.current?.cgContext else { return }
        try? pages.render(page - 1, in: Rect2D(rectForPage(page)), context: context,
                          scalingMode: scalingMode, autoRotate: autoRotate)
    }
}
#endif
