/**
 * @file LayoutValues.swift
 * @brief 定义排版外观偏好、页面归一化坐标、批注样式、章节分页进度与选区边界值类型。
 */

import EBookStyles
import Foundation

/**
 * @brief 描述电子书排版的阅读外观与版式偏好设置。
 */
public struct LayoutAppearance: Codable, Equatable, Sendable {
    public enum TextBackend: String, Codable, Sendable {
        #if !EBOOK_HB_ONLY
        case coreText
        public static let defaultBackend = Self.coreText
        #else
        public static let defaultBackend = Self.harfBuzz
        #endif
        case harfBuzz
    }

    public enum DrawingBackend: String, Codable, Sendable {
        case metal, coreGraphics
    }

    /// Stored with the book preferences and removed before building layout cache keys.
    public var epubDrawingBackend: DrawingBackend?

    // Missing in existing per-book settings. Canonicalize the default for cache equality.
    private var textLayoutBackend: TextBackend?
    public var textBackend: TextBackend {
        get { textLayoutBackend ?? .defaultBackend }
        set { textLayoutBackend = newValue == .defaultBackend ? nil : newValue }
    }

    /**
     * @brief 阅读配色主题模式。
     */
    public enum Theme: String, Codable, Sendable {
        /// @brief 亮色主题。
        case light
        /// @brief 纸张暖色主题。
        case paper
        /// @brief 暗色主题。
        case dark
    }

    /**
     * @brief 章节内容的阅读流模式。
     */
    public enum Flow: String, Codable, Sendable {
        /// @brief 分页阅读模式。
        case paginated
        /// @brief 连续滚动阅读模式。
        case scrolled
    }

    /**
     * @brief 正文字体族偏好。
     */
    public enum Font: String, Codable, Sendable {
        /// @brief 沿用出版商原始字体。
        case publication
        /// @brief 衬线字体。
        case serif
        /// @brief 无衬线字体。
        case sansSerif
    }

    /**
     * @brief 行距档位配置。
     */
    public enum LineSpacing: String, Codable, Sendable {
        /// @brief 沿用出版商行高设置。
        case publication
        /// @brief 紧凑行距。
        case compact
        /// @brief 标准行距。
        case regular
        /// @brief 宽松行距。
        case relaxed

        /**
         * @brief 计算在给定字号下需要额外增加的行间距（leading）。
         *
         * @param fontSize 当前文本字号（单位：点）。
         * @param publicationLineHeight 出版商声明的绝对行高；缺省时按字号的 1.24 倍估算。
         * @return 需附加在基准行高之上的额外行间距（单位：点）。
         */
        public func additionalLeading(at fontSize: CGFloat, publicationLineHeight: CGFloat? = nil) -> CGFloat {
            switch self {
            case .publication: max(0, (publicationLineHeight ?? fontSize * 1.24) - fontSize * 1.14)
            case .compact: 0
            case .regular: fontSize * 0.15
            case .relaxed: fontSize * 0.36
            }
        }
    }

    /**
     * @brief 字距档位配置。
     */
    public enum LetterSpacing: String, Codable, Sendable {
        /// @brief 沿用出版商字距。
        case publication
        /// @brief 紧凑字距。
        case tight
        /// @brief 标准字距。
        case regular
        /// @brief 宽松字距。
        case wide
    }

    /**
     * @brief 页边距档位配置。
     */
    public enum Margins: String, Codable, Sendable {
        /// @brief 沿用出版商默认边距。
        case publication
        /// @brief 窄边距。
        case narrow
        /// @brief 标准边距。
        case regular
        /// @brief 宽边距。
        case wide
    }

    /**
     * @brief 分栏布局模式。
     */
    public enum Columns: String, Codable, Sendable {
        /// @brief 按视口宽度自动决定单栏或双栏。
        case automatic
        /// @brief 强制单栏显示。
        case single
        /// @brief 强制双栏显示。
        case double
    }

    /**
     * @brief 固定版面电子书的初始缩放适配模式。
     */
    public enum FixedZoom: String, Codable, Sendable {
        /// @brief 完整适配整个页面。
        case fitPage
        /// @brief 按页面宽度适配。
        case fitWidth
        /// @brief 按实际原始尺寸 1:1 显示。
        case actualSize
    }

    /**
     * @brief 分页模式下的翻页动效样式。
     */
    public enum PageTurnEffect: String, Codable, Sendable {
        /// @brief 仿真卷页动画。
        case curl
        /// @brief 无动画瞬时切换。
        case instant
    }

    /**
     * @brief 使用指定的阅读外观与版式选项初始化配置。
     *
     * @param theme 配色主题，默认为 `.light`。
     * @param flow 阅读流模式，默认为 `.paginated`。
     * @param font 字体族偏好，默认为 `.publication`。
     * @param textSize 字号缩放百分比，默认为 `100`。
     * @param lineSpacing 行距档位，默认为 `.publication`。
     * @param letterSpacing 字距档位，默认为 `.publication`。
     * @param margins 页边距档位，默认为 `.publication`。
     * @param columns 分栏模式，默认为 `.automatic`。
     * @param fixedZoom 固定版面缩放模式，默认为 `.fitPage`。
     * @param pageTurnEffect 翻页动效偏好，默认为 `nil`。
     */
    public init(theme: Theme = .light, flow: Flow = .paginated, font: Font = .publication, textSize: Int = 100,
                lineSpacing: LineSpacing = .publication, letterSpacing: LetterSpacing = .publication,
                margins: Margins = .publication, columns: Columns = .automatic, fixedZoom: FixedZoom = .fitPage,
                pageTurnEffect: PageTurnEffect? = nil, textBackend: TextBackend = .defaultBackend) {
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
        self.textBackend = textBackend
    }

    /// @brief 当前选用的配色主题。
    public var theme: Theme
    /// @brief 当前选用的阅读流模式。
    public var flow: Flow
    /// @brief 当前选用的字体族。
    public var font: Font
    /// @brief 当前字号缩放百分比。
    public var textSize: Int
    /// @brief 当前行距档位。
    public var lineSpacing: LineSpacing
    /// @brief 当前字距档位。
    public var letterSpacing: LetterSpacing
    /// @brief 当前页边距档位。
    public var margins: Margins
    /// @brief 当前分栏模式。
    public var columns: Columns
    /// @brief 固定版面的缩放适配模式。
    public var fixedZoom: FixedZoom
    /// @brief 可选的翻页动效覆盖设置。
    public var pageTurnEffect: PageTurnEffect?

    /// @brief 允许设置的字号缩放百分比范围（70% 至 220%）。
    public static let textSizes = 70...220

    /**
     * @brief 将所有排版字形参数重置为出版商默认设置，保留主题与流模式等非排版偏好。
     */
    public mutating func restorePublicationTypography() {
        font = .publication
        textSize = 100
        lineSpacing = .publication
        letterSpacing = .publication
        margins = .publication
        columns = .automatic
    }
}

/**
 * @brief 表示页面内的归一化坐标点（通常处于 `[0, 1]` 范围）。
 */
public struct LayoutPagePoint: Codable, Equatable, Sendable {
    /**
     * @brief 使用归一化横纵坐标初始化页面点。
     *
     * @param x 归一化水平坐标。
     * @param y 归一化垂直坐标。
     */
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    /// @brief 归一化水平坐标。
    public let x: Double
    /// @brief 归一化垂直坐标。
    public let y: Double
}

/**
 * @brief 文本高亮与批注装饰样式命名空间。
 */
public enum LayoutDecoration {
    /**
     * @brief 文本装饰呈现方式。
     */
    public enum Style: String, Codable, Sendable {
        /// @brief 背景荧光高亮。
        case highlight
        /// @brief 底部下划线标记。
        case underline
    }

    /**
     * @brief 文本装饰预设颜色。
     */
    public enum Color: String, Codable, CaseIterable, Identifiable, Sendable {
        /// @brief 黄色。
        case yellow
        /// @brief 绿色。
        case green
        /// @brief 蓝色。
        case blue
        /// @brief 粉色。
        case pink
        /// @brief 紫色。
        case purple

        /// @brief 满足 `Identifiable` 的唯一标识符，即枚举值自身。
        public var id: Self { self }
    }
}

/**
 * @brief 章节分页统计与阅读进度定位模型命名空间。
 */
public enum LayoutProgress {
    /**
     * @brief 记录单个章节的分页边界、双页书叶映射、表格覆盖范围与标题锚点。
     */
    public struct ChapterPages: Sendable {
        /**
         * @brief 跨页或独立分页表格在章节中的文本范围映射。
         */
        public struct Table: Sendable {
            /// @brief 该表格片段所在的页面索引。
            let page: Int
            /// @brief 表格在章节源码文本中的完整 UTF-16 范围。
            let source: Range<Int>
            /// @brief 该页面中实际可见的表格单元格文本范围列表。
            let visibleText: [Range<Int>]
        }

        /// @brief 章节正文的总 UTF-16 字符长度。
        public let length: Int
        /// @brief 每一页结束时的源码 UTF-16 偏移量（单调递增）。
        public let pageEnds: [Int]
        /// @brief 每一页对应的书叶（leaf）索引区间。
        public let pageLeaves: [Range<Int>]
        /// @brief 双页合并展示时，每页第二书叶起始的源码偏移量；单叶页为 `nil`。
        public let secondLeafStarts: [Int?]
        /// @brief 章节内各表格页面片段的偏移映射列表。
        public let tables: [Table]
        /// @brief 章节内各标题锚点列表。
        public let titles: [ChapterTitle]
        /// @brief 章节总页数。
        public var count: Int { pageEnds.count }
        /// @brief 章节总书叶数。
        public var leafCount: Int { pageLeaves.last?.upperBound ?? 0 }

        /**
         * @brief 根据源码文本偏移量查找对应的书叶索引。
         *
         * @param offset 章节源码中的 UTF-16 偏移量。
         * @return 对应的书叶零基索引；章节为空或页面越界时返回 `nil`。
         */
        public func leafIndex(at offset: Int) -> Int? {
            guard let page = pageIndex(at: offset), pageLeaves.indices.contains(page) else { return nil }
            let first = pageLeaves[page].lowerBound
            if let threshold = secondLeafStarts[page], offset >= threshold { return first + 1 }
            return first
        }

        /**
         * @brief 根据书叶索引反查该书叶起始处的源码文本偏移量。
         *
         * @param leaf 书叶零基索引。
         * @return 书叶起始的源码 UTF-16 偏移量；索引无效时返回 `nil`。
         */
        public func sourceOffset(forLeaf leaf: Int) -> Int? {
            guard let page = pageLeaves.firstIndex(where: { $0.contains(leaf) }) else { return nil }
            if leaf > pageLeaves[page].lowerBound, let offset = secondLeafStarts[page] { return offset }
            if let ranges = tables.first(where: { $0.page == page })?.visibleText,
               let first = ranges.first(where: { !$0.isEmpty }) { return first.lowerBound }
            return page > 0 ? pageEnds[page - 1] : 0
        }

        /**
         * @brief 根据源码文本偏移量定位所在的页面索引。
         *
         * 优先匹配命中可见文本的表格页，否则对 `pageEnds` 执行二分查找。
         *
         * @param offset 章节源码中的 UTF-16 偏移量。
         * @return 对应的页面零基索引；无任何页面时返回 `nil`。
         */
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

    /**
     * @brief 表示章节内部的标题锚点及其文本偏移。
     */
    public struct ChapterTitle: Sendable {
        /**
         * @brief 创建一个章节标题锚点记录。
         *
         * @param offset 标题在章节文本中的 UTF-16 起始偏移。
         * @param title 标题文本内容。
         * @param navigationID 可选的目录导航条目 ID，默认为 `nil`。
         */
        public init(offset: Int, title: String, navigationID: Int? = nil) {
            self.offset = offset
            self.title = title
            self.navigationID = navigationID
        }

        /// @brief 标题在章节正文中的 UTF-16 起始偏移量。
        public let offset: Int
        /// @brief 标题展示文本。
        public let title: String
        /// @brief 关联的目录导航项标识；无对应导航项时为 `nil`。
        public var navigationID: Int? = nil
    }
}

/**
 * @brief 表示文本选区的起止端点方向。
 */
public enum LayoutSelectionEdge: CaseIterable, Hashable, Sendable {
    /// @brief 选区起始端。
    case start
    /// @brief 选区结束端。
    case end

    /// @brief 该端点在跨行或边界位置处对应的光标亲和方向。
    public var affinity: TextAffinity { self == .start ? .after : .before }
    /// @brief 与当前端点相对的另一端点。
    public var opposite: Self { self == .start ? .end : .start }
}

public extension LayoutPagePoint {
    /**
     * @brief 计算将当前归一化页面点对齐到指定视口坐标所需的画布平移偏移量。
     *
     * 结果会被钳制在 `[0, canvas - viewport]` 合法滚动范围内。
     *
     * @param rect 目标页面在画布坐标系下的矩形区域。
     * @param canvas 画布总尺寸。
     * @param viewport 视口可见区域尺寸。
     * @param viewportPoint 期望页面点落位到的视口坐标。
     * @return 钳制后的画布滚动偏移点。
     */
    func panOffset(in rect: CGRect, canvas: CGSize, viewport: CGSize,
                   at viewportPoint: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, canvas.width - viewport.width), max(0, rect.minX + rect.width * x - viewportPoint.x)),
                y: min(max(0, canvas.height - viewport.height), max(0, rect.minY + rect.height * y - viewportPoint.y)))
    }
}
