#if READER_LIBRARY_TESTS
@_spi(PDFRendering) import PDFCore
#else
import PDFKit
#if os(iOS)
import UIKit
#endif

extension PDFView {
    @MainActor
    public func applyReaderPageLayout(_ mode: PDFDisplayMode) {
        let page = currentPage
        #if os(iOS)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let usesPager = mode == .singlePage && !isPad
        if !usesPager && isUsingPageViewController {
            usePageViewController(false)
        }
        if isPad {
            displaysPageBreaks = mode != .singlePage
        }
        displayMode = mode
        displayDirection = usesPager ? .horizontal : .vertical
        if usesPager && !isUsingPageViewController {
            usePageViewController(true)
        }
        if page != nil { layoutIfNeeded() }
        #else
        displayDirection = .vertical
        displayMode = mode
        #endif
        if let page { go(to: page) }
    }
}

#endif

extension PDFDisplayMode {
    public var readerIsContinuous: Bool { self == .singlePageContinuous || self == .twoUpContinuous }
    public var readerShowsSpread: Bool { self == .twoUp || self == .twoUpContinuous }
}

#if !PDF_DIRECT_TEST
import PDFLabelCore
#if !READER_LIBRARY_TESTS
@_spi(PDFRendering) import class PDFCore.PDFDocumentRef
#endif

extension PDFPageLabels {
    public static func read(in document: PDFDocument) throws(LabelError) -> [LabelRange] {
        #if READER_LIBRARY_TESTS
        do { return try document.documentRef?.labelRanges() ?? [] }
        catch { throw LabelError.unsupportedPDFEdit }
        #else
        guard let data = document.dataRepresentation() else { throw LabelError.unsupportedPDFEdit }
        do { return try PDFDocumentRef(data: data).labelRanges() }
        catch { throw LabelError.unsupportedPDFEdit }
        #endif
    }
}
#endif
