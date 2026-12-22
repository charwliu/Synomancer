import CoreGraphics
import EBookLayout
import EBookStyles

/// Borrowed on the layout's executor. A native page must never cross an async boundary.
@_spi(Reader) public struct EBookNativePage {
    public let layout: EBookLayout
    public let index: Int
    public let selection: Range<Int>?
    public let highlights: [EBookLayout.Highlight]
    public let rubyMatch: EBookChapter.RubySearchMatch?
    public let fillsPaper: Bool
    public let tableOnly: Bool

    public init(layout: EBookLayout, index: Int, selection: Range<Int>? = nil,
                highlights: [EBookLayout.Highlight] = [], rubyMatch: EBookChapter.RubySearchMatch? = nil,
                fillsPaper: Bool = true, tableOnly: Bool = false) {
        self.layout = layout
        self.index = index
        self.selection = selection
        self.highlights = highlights
        self.rubyMatch = rubyMatch
        self.fillsPaper = fillsPaper
        self.tableOnly = tableOnly
    }

    public var isValid: Bool {
        layout.pages.indices.contains(index) && (!tableOnly || layout.pages[index].table != nil)
    }
}

@_spi(Reader) public protocol EBookNativeDrawing: Sendable {
    func draw(_ page: EBookNativePage, in context: CGContext)
}
