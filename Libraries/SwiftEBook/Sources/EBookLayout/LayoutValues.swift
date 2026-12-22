import EBookStyles
import Foundation

public struct LayoutAppearance: Codable, Equatable, Sendable {
    public enum Theme: String, Codable, Sendable { case light, paper, dark }
    public enum Flow: String, Codable, Sendable { case paginated, scrolled }
    public enum Font: String, Codable, Sendable { case publication, serif, sansSerif }
    public enum LineSpacing: String, Codable, Sendable {
        case publication, compact, regular, relaxed

        public func additionalLeading(at fontSize: CGFloat, publicationLineHeight: CGFloat? = nil) -> CGFloat {
            switch self {
            case .publication: max(0, (publicationLineHeight ?? fontSize * 1.24) - fontSize * 1.14)
            case .compact: 0
            case .regular: fontSize * 0.15
            case .relaxed: fontSize * 0.36
            }
        }
    }
    public enum LetterSpacing: String, Codable, Sendable { case publication, tight, regular, wide }
    public enum Margins: String, Codable, Sendable { case publication, narrow, regular, wide }
    public enum Columns: String, Codable, Sendable { case automatic, single, double }
    public enum FixedZoom: String, Codable, Sendable { case fitPage, fitWidth, actualSize }
    public enum PageTurnEffect: String, Codable, Sendable { case curl, instant }

    public init(theme: Theme = .light, flow: Flow = .paginated, font: Font = .publication, textSize: Int = 100,
                lineSpacing: LineSpacing = .publication, letterSpacing: LetterSpacing = .publication,
                margins: Margins = .publication, columns: Columns = .automatic, fixedZoom: FixedZoom = .fitPage,
                pageTurnEffect: PageTurnEffect? = nil) {
        self.theme = theme
        self.flow = flow
        self.font = font
        self.textSize = textSize
        self.lineSpacing = lineSpacing
        self.letterSpacing = letterSpacing
        self.margins = margins
        self.columns = columns
        self.fixedZoom = fixedZoom
        self.pageTurnEffect = pageTurnEffect
    }

    public var theme: Theme
    public var flow: Flow
    public var font: Font
    public var textSize: Int
    public var lineSpacing: LineSpacing
    public var letterSpacing: LetterSpacing
    public var margins: Margins
    public var columns: Columns
    public var fixedZoom: FixedZoom
    public var pageTurnEffect: PageTurnEffect?

    public static let textSizes = 70...220

    public mutating func restorePublicationTypography() {
        font = .publication
        textSize = 100
        lineSpacing = .publication
        letterSpacing = .publication
        margins = .publication
        columns = .automatic
    }
}

public struct LayoutPagePoint: Codable, Equatable, Sendable {
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public let x: Double
    public let y: Double
}

public enum LayoutDecoration {
    public enum Style: String, Codable, Sendable {
        case highlight, underline
    }

    public enum Color: String, Codable, CaseIterable, Identifiable, Sendable {
        case yellow, green, blue, pink, purple

        public var id: Self { self }
    }
}

public enum LayoutProgress {
    public struct ChapterPages: Sendable {
        public struct Table: Sendable {
            let page: Int
            let source: Range<Int>
            let visibleText: [Range<Int>]
        }

        public let length: Int
        public let pageEnds: [Int]
        public let pageLeaves: [Range<Int>]
        public let secondLeafStarts: [Int?]
        public let tables: [Table]
        public let titles: [ChapterTitle]
        public var count: Int { pageEnds.count }
        public var leafCount: Int { pageLeaves.last?.upperBound ?? 0 }

        public func leafIndex(at offset: Int) -> Int? {
            guard let page = pageIndex(at: offset), pageLeaves.indices.contains(page) else { return nil }
            let first = pageLeaves[page].lowerBound
            if let threshold = secondLeafStarts[page], offset >= threshold { return first + 1 }
            return first
        }

        public func sourceOffset(forLeaf leaf: Int) -> Int? {
            guard let page = pageLeaves.firstIndex(where: { $0.contains(leaf) }) else { return nil }
            if leaf > pageLeaves[page].lowerBound, let offset = secondLeafStarts[page] { return offset }
            if let ranges = tables.first(where: { $0.page == page })?.visibleText,
               let first = ranges.first(where: { !$0.isEmpty }) { return first.lowerBound }
            return page > 0 ? pageEnds[page - 1] : 0
        }

        public func pageIndex(at offset: Int) -> Int? {
            guard !pageEnds.isEmpty else { return nil }
            var tablePage: Int?
            for table in tables where table.source.contains(offset) {
                if table.visibleText.contains(where: { $0.contains(offset) }) { return table.page }
                if tablePage == nil { tablePage = table.page }
            }
            if let tablePage { return tablePage }
            var low = 0
            var high = pageEnds.count
            while low < high {
                let middle = (low + high) / 2
                if pageEnds[middle] > offset { high = middle }
                else { low = middle + 1 }
            }
            return min(low, pageEnds.count - 1)
        }
    }

    public struct ChapterTitle: Sendable {
        public init(offset: Int, title: String, navigationID: Int? = nil) {
            self.offset = offset
            self.title = title
            self.navigationID = navigationID
        }

        public let offset: Int
        public let title: String
        public var navigationID: Int? = nil
    }
}

public enum LayoutSelectionEdge: CaseIterable, Hashable, Sendable {
    case start, end

    public var affinity: TextAffinity { self == .start ? .after : .before }
    public var opposite: Self { self == .start ? .end : .start }
}

public extension LayoutPagePoint {
    func panOffset(in rect: CGRect, canvas: CGSize, viewport: CGSize,
                   at viewportPoint: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, canvas.width - viewport.width), max(0, rect.minX + rect.width * x - viewportPoint.x)),
                y: min(max(0, canvas.height - viewport.height), max(0, rect.minY + rect.height * y - viewportPoint.y)))
    }
}
