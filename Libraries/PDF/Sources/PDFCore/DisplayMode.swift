import PDFLabelCore

public enum PDFDisplayMode: Int, Sendable, CaseIterable {
    case singlePage = 0
    case singlePageContinuous = 1
    case twoUp = 2
    case twoUpContinuous = 3

    public var isContinuous: Bool { self == .singlePageContinuous || self == .twoUpContinuous }
    public var showsSpread: Bool { self == .twoUp || self == .twoUpContinuous }

    public func pageStops(pageCount: Int, displaysAsBook: Bool) -> PDFPageStops {
        PDFPageStops(pageCount: pageCount, spread: showsSpread, cover: displaysAsBook)
    }
}
