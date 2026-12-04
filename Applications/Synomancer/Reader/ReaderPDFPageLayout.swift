import PDFKit

enum ReaderPDFFitMode {
    case page, width

    func factor(current: CGFloat, row: CGSize, viewport: CGSize) -> CGFloat? {
        guard current.isFinite, current > 0, row.width > 0, row.height > 0,
              viewport.width > 0, viewport.height > 0 else { return nil }
        let width = viewport.width / row.width
        let ratio = self == .width ? width : min(width, viewport.height / row.height)
        let factor = current * ratio
        return factor.isFinite && factor > 0 ? factor : nil
    }
}

extension PDFView {
    @MainActor
    func applyReaderPageLayout(_ mode: PDFDisplayMode) {
        let page = currentPage
        #if os(iOS)
        let usesPager = mode == .singlePage
        if !usesPager && isUsingPageViewController {
            usePageViewController(false)
        }
        displayMode = mode
        displayDirection = usesPager ? .horizontal : .vertical
        if usesPager && !isUsingPageViewController {
            usePageViewController(true)
        }
        if page != nil { layoutIfNeeded() }
        #else
        displayMode = mode
        #endif
        if let page { go(to: page) }
    }
}
