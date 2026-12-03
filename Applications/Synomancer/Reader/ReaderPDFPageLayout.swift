import PDFKit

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
