/**
 * @file EBookTypography.swift
 * @brief 实现电子书书写模式解析、字形与嵌入字体回退、竖排混排与纵中横、注音（Ruby）、SVG 文本属性及主题配色构建。
 */

import PublicationCore
import EBookStyles
#if !EBOOK_HB_ONLY
import CoreText
#else
import CoreGraphics
#endif
import GraphicsCoreHB
import Foundation

/**
 * @brief 描述文档或容器的文本书写模式与行推进方向。
 */
public enum EBookWritingMode: String, Sendable {
    /// @brief 水平横排，行从上到下推进（`horizontal-tb`）。
    case horizontal
    /// @brief 垂直直排，列从右向左推进（`vertical-rl`）。
    case verticalRightToLeft
    /// @brief 垂直直排，列从左向右推进（`vertical-lr`）。
    case verticalLeftToRight

    /**
     * @brief 从 CSS 声明字典中提取书写模式属性值（依次检查标准属性与 `-epub-`/`-webkit-` 前缀）。
     *
     * @param declarations 元素的 CSS 声明字典。
     * @return 小写化后的书写模式取值字符串；未声明时返回 `nil`。
     */
    public static func cssValue(in declarations: [String: String]) -> String? {
        (declarations["writing-mode"] ?? declarations["-epub-writing-mode"] ?? declarations["-webkit-writing-mode"])?.lowercased()
    }

    /**
     * @brief 将 CSS 或历史 SVG/EPUB 书写模式关键字映射为 `EBookWritingMode`。
     *
     * @param value 已小写化的书写模式属性值。
     * @return 对应的书写模式枚举值；不可识别时返回 `nil`。
     */
    public static func authored(_ value: String?) -> Self? {
        switch value {
        case "vertical-rl", "tb-rl", "tb": return .verticalRightToLeft
        case "vertical-lr", "tb-lr": return .verticalLeftToRight
        case "horizontal-tb", "lr-tb", "lr", "rl-tb", "rl", "initial": return .horizontal
        default: return nil
        }
    }

    /**
     * @brief 检查 CSS 声明中的书写模式取值是否受当前排版引擎支持。
     *
     * @param declarations 元素的 CSS 声明字典。
     * @return 未声明、为受支持模式或为全局继承重置关键字时返回 `true`。
     */
    public static func supportsCSS(in declarations: [String: String]) -> Bool {
        guard let value = cssValue(in: declarations) else { return true }
        return authored(value) != nil || ["inherit", "unset", "revert", "revert-layer"].contains(value)
    }

    #if !EBOOK_HB_ONLY
    /// @brief 对应的 Core Text 文本帧行推进方向（`CTFrameProgression`）。
    public var progression: CTFrameProgression {
        switch self {
        case .horizontal: .topToBottom
        case .verticalRightToLeft: .rightToLeft
        case .verticalLeftToRight: .leftToRight
        }
    }
    #endif
}

/**
 * @brief 章节排版文字样式构建器与字体属性容器。
 *
 * 将章节元素树与 CSS 样式表解析为供所选后端排版的 `NSAttributedString`，
 * 同时产出注音（Ruby）、竖排纵中横（`text-combine-upright`）、直排内嵌横排块、
 * 表格书写轴、SVG 文本实例化回调以及字体嵌入回退结果。
 */
public struct EBookTypography {
    let usesHB: Bool
    let embeddedFonts: [HBFonts]

    // SVG definitions and alternative labels may use scripts absent from visible text.
    func hbText(_ text: NSAttributedString, chapter: EBookChapter, mode: EBookWritingMode) throws -> EBookHBText {
        var resources: HBFonts?
        if chapter.fixedMarkup {
            let sample = NSMutableAttributedString(attributedString: svgDefinitionText)
            for element in chapter.elements where element.name == "img" {
                if let alt = element.attributes["alt"], !alt.isEmpty {
                    sample.append(imageAlternative(alt, at: element.range.lowerBound))
                }
            }
            if sample.length > 0 {
                sample.append(text)
                resources = try EBookHBText(sample, embedded: embeddedFonts, mode: mode).fonts
            }
        }
        return try EBookHBText(text, embedded: embeddedFonts, mode: mode, resources: resources)
    }

    /// @brief 竖排侧放拉丁小写降部字母的光学抬升量自定义属性键。
    static let verticalDescenderLift = NSAttributedString.Key("SynomancerVerticalDescenderLift")
    /// @brief 标记局部元素书写模式（如固定版式、表格或横排块）的自定义属性键。
    private static let localWritingMode = NSAttributedString.Key("SynomancerLocalWritingMode")
    /// @brief 携带 SVG 文本描边或引用填充绘制参数字典的自定义属性键。
    static let svgPaint = NSAttributedString.Key("SynomancerSVGTextPaint")
    /// @brief 标记 SVG 文本片段是否禁用指针命中测试的自定义属性键。
    static let svgPointerDisabled = NSAttributedString.Key("SynomancerSVGPointerDisabled")
    /// @brief 标记 SVG 文本片段是否因 `visibility: hidden` 隐藏绘制的自定义属性键。
    static let svgHidden = NSAttributedString.Key("SynomancerSVGHidden")
    /// @brief 记录 SVG 文本片段基线垂直偏移量（点值）的自定义属性键。
    static let svgBaselineOffset = NSAttributedString.Key("SynomancerSVGTextBaselineOffset")
    /// @brief 记录 SVG 文本片段计算后行高（点值）的自定义属性键。
    static let svgLineHeight = NSAttributedString.Key("SynomancerSVGTextLineHeight")
    /// @brief 记录 SVG 文本空白折叠策略原始值的自定义属性键。
    static let svgWhitespace = NSAttributedString.Key("SynomancerSVGWhitespace")
    /// @brief 记录 SVG 文本断行策略位标志（`SVGWrapPolicy.rawValue`）的自定义属性键。
    static let svgWrapPolicy = NSAttributedString.Key("SynomancerSVGWrapPolicy")
    /// @brief 标记 SVG 竖排中需手动保持直立（非字体原生竖排变体）字形的自定义属性键。
    static let svgUprightGlyph = NSAttributedString.Key("SynomancerSVGUprightGlyph")
    /// @brief 临时记录 SVG 文本字符朝向策略字符串的自定义属性键。
    private static let svgOrientation = NSAttributedString.Key("SynomancerSVGTextOrientation")
    /// @brief 匹配 Unicode Vertical_Orientation 为直立或转换型（`U`/`Tu`/`Tr`）字符的正则表达式。
    private static let verticalVariants = try! NSRegularExpression(pattern: #"^[\p{vo=U}\p{vo=Tu}\p{vo=Tr}]"#)
    /// @brief 适用 `word-spacing` 调整的空格字符集（普通空格与不间断空格）。
    private static let wordSpaces = CharacterSet(charactersIn: " \u{00a0}")

    /**
     * @brief SVG 竖排文本的字符朝向模式（`text-orientation`）。
     */
    private enum SVGTextOrientation: String {
        /// @brief 东亚字符直立、拉丁等字符侧放（`mixed`）。
        case mixed
        /// @brief 所有字符均保持直立（`upright`）。
        case upright
        /// @brief 所有字符顺时针旋转 90 度侧放（`sideways`）。
        case sideways
    }

    /**
     * @brief SVG 流动文本的断词与紧急换行策略位集合。
     */
    struct SVGWrapPolicy: OptionSet, Sendable {
        /// @brief 位掩码原始整型值。
        let rawValue: Int
        /// @brief 允许在任意字符间断开（`word-break: break-all`）。
        static let breakAll = Self(rawValue: 1)
        /// @brief 禁止在 CJK 字符间随意断行（`word-break: keep-all`）。
        static let keepAll = Self(rawValue: 2)
        /// @brief 行内无法容纳长词时允许紧急断词（`overflow-wrap: break-word` / `anywhere`）。
        static let emergency = Self(rawValue: 4)
    }

    /// @brief 需收集并透传给 SVG 文本绘制层的描边相关 CSS/SVG 属性名集合。
    private static let svgStrokeProperties: Set<String> = [
        "stroke", "stroke-width", "stroke-opacity", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit",
        "stroke-dasharray", "stroke-dashoffset", "paint-order", "vector-effect"
    ]

    /**
     * @brief 竖排纵中横（`text-combine-upright`）的合成规则。
     */
    private enum Combination: Equatable {
        /// @brief 将整个行内元素内容作为一个横排字符块合成（`all`）。
        case all
        /// @brief 将不超过指定位数的连续 ASCII 数字合成横排块（`digits <n>`，范围 2...4）。
        case digits(Int)

        /**
         * @brief 解析 CSS `text-combine-upright` 或前缀属性值。
         *
         * @param value 属性取值字符串。
         */
        init?(_ value: String) {
            let words = value.lowercased().split(whereSeparator: \.isWhitespace)
            if words == ["all"] || words == ["horizontal"] { self = .all }
            else if words == ["digits"] { self = .digits(2) }
            else if words.count == 2, words[0] == "digits", let count = Int(words[1]), (2...4).contains(count) {
                self = .digits(count)
            } else { return nil }
        }
    }

    /**
     * @brief SVG 文本支持的基线类型（用于 `dominant-baseline` 与 `alignment-baseline`）。
     */
    private enum SVGBaseline: String, Hashable {
        /// @brief 拉丁字母基线。
        case alphabetic
        /// @brief 居中基线（直排默认基线）。
        case central
        /// @brief x 高度中线基线。
        case middle
        /// @brief 表意文字底基线。
        case ideographic
        /// @brief 数学公式居中基线。
        case mathematical
        /// @brief 悬挂基线。
        case hanging
        /// @brief 文本顶部边界基线（`text-top` / `text-before-edge`）。
        case textTop = "text-top"
        /// @brief 文本底部边界基线（`text-bottom` / `text-after-edge`）。
        case textBottom = "text-bottom"

        /**
         * @brief 从 SVG/CSS 基线关键字构造枚举值（兼容旧版 `before-edge`/`after-edge` 别名）。
         *
         * @param value 小写化后的基线关键字字符串。
         */
        init?(_ value: String) {
            switch value {
            case "text-before-edge", "before-edge": self = .textTop
            case "text-after-edge", "after-edge": self = .textBottom
            case "auto": self = .alphabetic
            default: self.init(rawValue: value)
            }
        }

        /**
         * @brief 计算指定字体中当前基线相对于字母基线的高度偏移。
         *
         * @param font 待测量的 Core Text 字体实例。
         * @return 基线相对字母基线的纵向偏移量（向上为正）。
         */
        #if !EBOOK_HB_ONLY
        func height(in font: CTFont) -> CGFloat {
            let baseline: CFString
            let fallback: CGFloat
            switch self {
            case .alphabetic: return 0
            case .middle: return CTFontGetXHeight(font) / 2
            case .textTop: return CTFontGetAscent(font)
            case .textBottom: return -CTFontGetDescent(font)
            case .central:
                baseline = kCTBaselineClassIdeographicCentered
                fallback = (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
            case .ideographic:
                baseline = kCTBaselineClassIdeographicLow
                fallback = -CTFontGetDescent(font)
            case .hanging:
                baseline = kCTBaselineClassHanging
                fallback = CTFontGetSize(font) * 0.6
            case .mathematical:
                baseline = kCTBaselineClassMath
                fallback = CTFontGetXHeight(font) / 2
            }
            // Align the font's selected baseline to zero so Core Text can apply its font tables.
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: [
                .init(TextAttribute.font as String): font,
                .init(kCTBaselineClassAttributeName as String): baseline,
                .init(kCTBaselineReferenceInfoAttributeName as String): [baseline as String: 0]
            ]))
            guard let run = (CTLineGetGlyphRuns(line) as! [CTRun]).first,
                  CTRunGetGlyphCount(run) > 0 else { return fallback }
            var origin = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &origin)
            return origin.y.isFinite ? -origin.y : fallback
        }
        #endif
    }

    /**
     * @brief SVG 文本行高取值模式。
     */
    private enum SVGLineHeight: Equatable {
        /// @brief 使用字体默认行高（上升部 + 下降部 + 行间距）。
        case normal
        /// @brief 绝对点值行高。
        case points(CGFloat)
        /// @brief 相对字号的倍率行高。
        case multiple(CGFloat)

        /**
         * @brief 在给定字体下解析实际行高点值。
         *
         * @param font 当前使用的 Core Text 字体。
         * @return 最终行高（点）。
         */
        func points(in font: EBookFont) -> CGFloat {
            switch self {
            case .normal: return font.ascent + font.descent + font.leading
            case .points(let height): return height
            case .multiple(let multiple): return font.size * multiple
            }
        }
    }

    /**
     * @brief SVG 文本节点继承与计算后的基线上下文状态。
     */
    private struct SVGBaselineStyle: Equatable {
        /// @brief 当前节点是否处于 SVG 文本根节点或其子树内部。
        var inText = false
        /// @brief 继承或显式设置的主导基线。
        var dominant: SVGBaseline?
        /// @brief 当前节点的对齐基线覆盖值。
        var alignment: SVGBaseline?
        /// @brief 当前节点的行高设置，用于解析百分比 `baseline-shift`。
        var lineHeight = SVGLineHeight.normal
        /// @brief 节点自身产生的基线偏移量（供子节点 `baseline-shift: inherit` 继承）。
        var ownShift: CGFloat = 0
        /// @brief 从文本根向下累计的总 `baseline-shift` 偏移量。
        var shift: CGFloat = 0
        /// @brief 综合基线对齐差与累计位移后最终应用的垂直偏移量。
        var offset: CGFloat = 0
    }

    /**
     * @brief 单个章节元素沿 DOM 树继承与层叠计算后的完整文字排版样式。
     */
    private struct Style: Equatable {
        /// @brief 未叠加阅读器缩放倍率前的基准字号（点）。
        var size: CGFloat = 18
        /// @brief 按优先级排列的 CSS `font-family` 字体族列表。
        var fontFamilies: [String] = []
        /// @brief 是否粗体。
        var bold = false
        /// @brief 是否斜体。
        var italic = false
        /// @brief 是否等宽字体（如 `<code>`、`<pre>`）。
        var monospace = false
        /// @brief 是否显示下划线。
        var underline = false
        /// @brief 是否位于超链接内部。
        var link = false
        /// @brief 是否由 `font-kerning: none` 禁用字偶距。
        var disablesFontKerning = false
        /// @brief 由 `font-variant-ligatures` 解析出的 OpenType 连字特性字典。
        var ligatureFeatures: [String: Int] = [:]
        /// @brief 由 `font-feature-settings` 解析出的底层 OpenType 字体特性字典。
        var fontFeatures: [String: Int] = [:]
        /// @brief 字符间距（`letter-spacing`）；为 `nil` 时采用常规间距。
        var letterSpacing: CGFloat?
        /// @brief 单词间距附加量（`word-spacing`）。
        var wordSpacing: CGFloat = 0
        /// @brief 出版商声明的行高点值；为 `nil` 时采用默认行高。
        var lineHeight: CGFloat?
        /// @brief 段落水平对齐方式。
        var alignment: ParagraphAlignment = .natural
        /// @brief 嵌套列表项累计的起始侧缩进量。
        var listInset: CGFloat = 0
        var listMarkerWidth: CGFloat?
        var boxLeft: CGFloat = 0
        var boxRight: CGFloat = 0
        var marginBefore: CGFloat?
        var marginAfter: CGFloat?
        var uppercase = false
        /// @brief 段落首行缩进（`text-indent`）。
        var firstLineIndent: CGFloat = 0
        /// @brief 基础双向文本书写方向。
        var direction: ParagraphDirection = .natural
        /// @brief 文本书写模式。
        var mode = EBookWritingMode.horizontal
        /// @brief 竖排纵中横规则；未启用时为 `nil`。
        var combination: Combination?
        /// @brief 当前生效的 BCP 47 语言标签（用于字形选型与断字）。
        var language: String?
        /// @brief 显式文本颜色声明字符串。
        var color: String?
        /// @brief SVG 文本填充色或绘制服务引用（`fill`）。
        var svgFill: String?
        /// @brief SVG 文本填充不透明度（`fill-opacity`）。
        var svgFillOpacity: CGFloat = 1
        /// @brief SVG 文本描边属性字典。
        var svgStroke: [String: String] = [:]
        /// @brief SVG 文本指针事件命中策略。
        var svgPointerEvents = EBookFixedPage.SVGPointerEvents.auto
        /// @brief SVG 文本是否可见。
        var svgVisible = true
        /// @brief SVG 文本基线计算状态。
        var svgBaseline = SVGBaselineStyle()
        /// @brief SVG 竖排字符朝向策略。
        var svgOrientation = SVGTextOrientation.mixed
        /// @brief SVG 文本空白处理策略。
        var svgWhitespace = EBookTextBuilder.Whitespace.normal
        /// @brief SVG 流动文本断词与换行策略。
        var svgWrapPolicy: SVGWrapPolicy = []

        /**
         * @brief 判断在给定书写模式下是否应关闭字体原生字偶距（同时检查 `font-feature-settings` 的 `kern`/`vkrn` 与 `font-kerning`）。
         *
         * @param mode 当前文本运行所属的书写模式。
         * @return 应抑制字偶距时返回 `true`。
         */
        func suppressesKerning(in mode: EBookWritingMode) -> Bool {
            let tag = mode == .horizontal ? "kern" : "vkrn"
            return fontFeatures[tag].map { $0 == 0 } ?? disablesFontKerning
        }
    }

    /**
     * @brief 已预排版完成的注音（Ruby）条目，关联正文基础文本范围与注音行。
     */
    struct Ruby {
        /// @brief 原始章节注音语义描述。
        let source: EBookChapter.RubyReading
        /// @brief 已应用字体与回退的注音文本行。
        let line: EBookLayout.Line
        /// @brief 基准正文字体的上升部高度。
        let baseAscent: CGFloat
        /// @brief 注音文本使用的字号（点）。
        let readingSize: CGFloat

        /// @brief 被注音正文在章节文本中的 UTF-16 范围。
        var base: Range<Int> { source.base }
        /// @brief 注音读音文本对象。
        var reading: EBookText { source.text }
        /// @brief 为避免与上一行重叠而需要预留的合并上升部总高度。
        var reservedAscent: CGFloat { baseAscent + readingSize * 1.2 }
    }

    /**
     * @brief 竖排文本中的纵中横（`text-combine-upright`）横向合成单元。
     */
    struct CombinedText {
        /// @brief 在章节文本中的 UTF-16 范围。
        let source: Range<Int>
        /// @brief 合成行的局部索引基于该字符串，独立于正文中的占位符。
        let string: String
        /// @brief 横排合成后的排版行。
        let line: EBookLayout.Line
        /// @brief 所处竖排正文的基准字号（em）。
        let em: CGFloat
        /// @brief 将合成行居中对齐到竖排中心线所需的绘制原点偏移。
        let origin: CGPoint
        /// @brief 当合成宽度或高度超出 1em 时应用的压缩缩放比例。
        let scale: CGSize

        // Core Text places upright glyphs around the vertical column's baseline.
        /// @brief 合成单元相对竖排基线的下行占位半径（等于 `em / 2`）。
        var descent: CGFloat { em / 2 }
    }

    /**
     * @brief 直排章节中显式声明为横排的块级元素描述符。
     */
    struct HorizontalBlock {
        /// @brief 对应的块级章节元素。
        let element: EBookChapter.Element
        /// @brief CSS `width` 声明原文。
        let width: String?
        /// @brief CSS `min-width` 声明原文。
        let minWidth: String?
        /// @brief CSS `max-width` 声明原文。
        let maxWidth: String?
        /// @brief 元素缩放后的当前 `em` 基准字号。
        let em: CGFloat

        /**
         * @brief 结合元素的 `width`/`min-width`/`max-width` 约束与可用空间计算横排块最终宽度。
         *
         * @param natural 内容的自然测量宽度。
         * @param available 页面或容器提供的最大可用宽度。
         * @return 裁剪后的正有限宽度。
         */
        func fittedWidth(natural: CGFloat, available: CGFloat) -> CGFloat {
            let requested = EBookFixedPage.length(width, relative: available, em: em) ?? natural
            let lower = EBookFixedPage.length(minWidth, relative: available, em: em) ?? 0
            let upper = EBookFixedPage.length(maxWidth, relative: available, em: em) ?? available
            return min(available, max(1, lower, min(requested, upper)))
        }
    }

    /// @brief 章节主体文本的完整排版属性字符串。
    let attributed: NSAttributedString
    /// @brief 固定版式下 `<defs>` 等 SVG 定义子树内的文本属性字符串。
    let svgDefinitionText: NSAttributedString
    /// @brief `<use>` 实例化上下文中的祖先元素及其声明字典对类型别名。
    typealias SVGAncestor = (element: EBookChapter.Element, declarations: [String: String])

    /**
     * @brief SVG 文本动态实例化时的宿主上下文（用于 `<clipPath>` 裁剪引用或 `<use>` 复用）。
     */
    enum SVGInstance {
        /// @brief 在指定宿主元素上下文中求值的裁剪路径文本实例。
        case clip(host: EBookChapter.Element)
        /// @brief 通过 `<use>` 复用的文本实例，携带实例根路径、祖先链及继承的 CSS 变量。
        case use(root: [Int], ancestors: [SVGAncestor], variables: EBookCSS.Variables)
    }

    /**
     * @brief 请求实例化 SVG 文本时的内容形态。
     */
    enum SVGTextContent {
        /// @brief 渲染原始文本内容。
        case original
        /// @brief 生成与该元素样式一致的截断省略号（横排 `…`、竖排 `⋮`）。
        case ellipsis
    }

    /// @brief 在固定版式下按给定实例上下文动态生成 SVG 文本或省略号属性字符串的闭包类型。
    typealias SVGTextInstance = (SVGInstance?, EBookChapter.Element, SVGTextContent) throws -> NSAttributedString?
    /// @brief SVG 文本按需实例化回调（流式章节中恒返回 `nil` 并释放内部样式表以节省内存）。
    let svgTextInstance: SVGTextInstance
    /// @brief 章节主体文档生效的顶层书写模式。
    let writingMode: EBookWritingMode
    /// @brief 章节中全部预排版的注音（Ruby）条目。
    let rubyGroups: [Ruby]
    /// @brief 竖排章节中提取出的纵中横合成单元列表。
    let combinedText: [CombinedText]
    /// @brief 直排章节中顶层互不重叠的内嵌横排块列表。
    let horizontalBlocks: [HorizontalBlock]
    /// @brief 流式章节中各 `<table>` 元素路径到其对应书写坐标轴的映射。
    let tableAxes: [[Int]: EBookTableAxes]
    /// @brief 由内联元素通过 CSS `display: block` 引入的显式块级换行 UTF-16 偏移列表（升序）。
    struct ImageParagraph {
        let path: [Int]
        let style: AnyObject
        let isImageOnly: Bool
    }
    let imageParagraphs: [[Int]: ImageParagraph]
    let listMarkers: [[Int]: String]
    static let uppercaseText = NSAttributedString.Key("EBookUppercaseText")

    struct FlowBox {
        let background: CGColor?
        let borders: [EBookBoxBorder.Side: EBookBoxBorder]
        let padding: EBookBoxInsets
        let margin: EBookBoxInsets
        let left: CGFloat
        let right: CGFloat

        var topSpace: CGFloat { margin.top + padding.top + (borders[.top]?.visibleWidth ?? 0) }
        var bottomSpace: CGFloat { margin.bottom + padding.bottom + (borders[.bottom]?.visibleWidth ?? 0) }
    }

    let flowBoxes: [[Int]: FlowBox]
    let flowBoxLineBreaks: Set<Int>

    let authoredBlockBreaks: [Int]
    let authoredPageBreaks: [[Int]: (before: Bool, after: Bool)]
    /// @brief 流式横排章节中带有 CSS/HTML `clear` 清除浮动属性的元素路径到取值的映射。
    let floatClearances: [[Int]: String]
    /// @brief 文档默认文本属性字典，供空文本或替代文本回退使用。
    private let defaultAttributes: [NSAttributedString.Key: Any]

    /**
     * @brief 轻量级预检流式章节主体（`<body>` 祖先链）的最终书写模式，无需构建完整属性字符串。
     *
     * @param chapter 待检测的章节对象。
     * @param stylesheet 章节对应的 CSS 样式表。
     * @return 解析得到的文档书写模式。
     */
    public static func reflowWritingMode(in chapter: EBookChapter, stylesheet: EBookCSS) -> EBookWritingMode {
        let path = chapter.elements.first { $0.name == "body" }?.path ?? []
        var style = Style()
        style.size = 18
        for depth in 0...path.count {
            guard let element = chapter.element(at: Array(path.prefix(depth))) else { continue }
            style = resolvedStyle(for: element, declarations: stylesheet.declarations(for: element),
                                  inherited: style, fixed: false, baseSize: 18)
        }
        return style.mode
    }

    /**
     * @brief 为整个章节解析 CSS 文字样式、加载嵌入字体并构建排版所需的全部属性字符串与辅助结构。
     *
     * @param chapter 源章节模型。
     * @param stylesheet 章节样式表。
     * @param appearance 当前阅读外观配置（字号、字体覆写、字距、行距与主题）。
     * @param publication 可选的出版物资源访问接口，用于读取 `@font-face` 嵌入字体数据。
     * @throws 当任务被取消或章节元素树结构损坏时抛出错误。
     */
    init(chapter: EBookChapter, stylesheet: EBookCSS, appearance: LayoutAppearance,
         publication: (any LayoutPublication)? = nil) throws {
        let baseSize = chapter.fixedMarkup ? 16.0 : 18.0
        let textScale = CGFloat(min(max(appearance.textSize, LayoutAppearance.textSizes.lowerBound), LayoutAppearance.textSizes.upperBound)) / 100
        var initialStyle = Style()
        initialStyle.size = baseSize
        var embedded = EmbeddedFonts(faces: stylesheet.fontFaces, publication: publication)
        var fontCache: [FontKey: ResolvedFamily] = [:]
        #if !EBOOK_HB_ONLY
        var baselineHeights: [CTFont: [SVGBaseline: CGFloat]] = [:]
        #endif

        // Inline font and language changes keep the enclosing paragraph's metrics.
        var paragraphs: [ParagraphKey: AnyObject] = [:]
        // Reflowable text often alternates between a few inline styles. Keep the
        // lookup bounded even in chapters with many distinct authored styles.
        var recentAttributes: [(style: Style, mode: EBookWritingMode, paragraph: AnyObject,
                                values: [NSAttributedString.Key: Any])] = []
        var nextSlot = 0
        func resolvedParagraph(for paragraph: Style) -> AnyObject {
            let key = ParagraphKey(alignment: paragraph.alignment, direction: paragraph.direction,
                                   size: paragraph.size, lineHeight: paragraph.lineHeight,
                                   listInset: paragraph.listInset, firstLineIndent: paragraph.firstLineIndent,
                                   listMarkerWidth: paragraph.listMarkerWidth,
                                   boxLeft: paragraph.boxLeft, boxRight: paragraph.boxRight,
                                   marginBefore: paragraph.marginBefore, marginAfter: paragraph.marginAfter)
            if let cached = paragraphs[key] { return cached }
            let resolved = Self.paragraph(key, appearance: appearance)
            if paragraphs.count < 128 { paragraphs[key] = resolved }
            return resolved
        }

        func textAttributes(for style: Style, mode: EBookWritingMode,
                            enclosing: Style? = nil) -> [NSAttributedString.Key: Any] {
            let paragraph = enclosing ?? style
            let resolved = resolvedParagraph(for: paragraph)
            if !chapter.fixedMarkup, let cached = recentAttributes.first(where: {
                $0.paragraph === resolved && $0.mode == mode && $0.style == style
            }) {
                return cached.values
            }
            var attributes = Self.attributes(for: style, mode: mode, appearance: appearance, paragraph: resolved,
                                             fonts: &fontCache, embedded: &embedded)
            if style.uppercase { attributes[Self.uppercaseText] = true }
            #if !EBOOK_HB_ONLY
            if style.direction != paragraph.direction, style.direction != .natural {
                attributes[.init(TextAttribute.writingDirection as String)] = [style.direction.rawValue]
            }
            #endif
            if !chapter.fixedMarkup {
                let entry = (style, mode, resolved, attributes)
                if recentAttributes.count < 4 {
                    recentAttributes.append(entry)
                } else {
                    recentAttributes[nextSlot] = entry
                    nextSlot = (nextSlot + 1) % recentAttributes.count
                }
            }
            return attributes
        }

        func resolve(_ element: EBookChapter.Element, declarations: [String: String], inherited: Style) -> Style {
            var style = Self.resolvedStyle(for: element, declarations: declarations, inherited: inherited,
                                           fixed: chapter.fixedMarkup, baseSize: baseSize)
            if chapter.fixedMarkup {
                Self.resolveSVGBaseline(for: element, declarations: declarations, inherited: inherited, style: &style,
                    font: { Self.styledFont(for: $0, appearance: appearance, fonts: &fontCache, embedded: &embedded).primary },
                    height: { baseline, font in
                        #if !EBOOK_HB_ONLY
                        if case .native(let font) = font {
                            if let cached = baselineHeights[font]?[baseline] { return cached }
                            let height = baseline.height(in: font)
                            baselineHeights[font, default: [:]][baseline] = height
                            return height
                        }
                        #endif
                        switch baseline {
                        case .alphabetic: return 0
                        case .central: return (font.ascent - font.descent) / 2
                        case .middle, .mathematical: return font.xHeight / 2
                        case .textTop: return font.ascent
                        case .textBottom, .ideographic: return -font.descent
                        case .hanging: return font.size * 0.6
                        }
                    })
                if element.name == "foreignobject" {
                    style.svgFill = nil
                    style.svgFillOpacity = 1
                    style.svgStroke = [:]
                    style.svgBaseline = .init()
                }
            }
            return style
        }

        var styles = Dictionary<[Int], Style>(minimumCapacity: chapter.elements.count)
        var combinationScopes: [[Int]: [Int]] = [:]
        var horizontalCandidates: [HorizontalBlock] = []
        var tableAxes: [[Int]: EBookTableAxes] = [:]
        var tableContent = Set<[Int]>()
        var blockBreaks: Set<Int> = []
        var pageBreaks: [[Int]: (before: Bool, after: Bool)] = [:]
        var hidden: Set<[Int]> = []
        var clearances: [[Int]: String] = [:]
        var paragraphPaths = Set<[Int]>()
        var listMarkers: [[Int]: String] = [:]
        var flowBoxes: [[Int]: FlowBox] = [:]
        var insideFlowBox = Set<[Int]>()
        var flowBoxLineBreaks = Set<Int>()
        let source = chapter.text.string as NSString
        var documentMode = initialStyle.mode
        var bodyStyle: Style?
        for element in chapter.elements {
            try Task.checkCancellation()
            let parent = Array(element.path.dropLast())
            let inherited = styles[parent] ?? initialStyle
            let declarations = chapter.fixedMarkup && element.namespace == EBookMarkup.svgNamespace
                ? stylesheet.svgDeclarations(for: element) : stylesheet.declarations(for: element)
            var style = resolve(element, declarations: declarations, inherited: inherited)
            style.listMarkerWidth = nil
            let display = declarations["display"]?.lowercased()
            if display == "none" || hidden.contains(parent) { hidden.insert(element.path) }
            style.marginBefore = nil
            style.marginAfter = nil
            if !chapter.fixedMarkup {
                switch declarations["text-transform"]?.lowercased() {
                case "uppercase": style.uppercase = true
                case "none", "lowercase", "capitalize", "initial": style.uppercase = false
                default: break
                }
            }
            if !chapter.fixedMarkup, !hidden.contains(element.path), !tableContent.contains(parent),
               style.mode == .horizontal, declarations["visibility"] != "hidden" {
                func insets(_ property: String) -> EBookBoxInsets {
                    func side(_ side: String) -> CGFloat {
                        let points = declarations[property + "-" + side].flatMap {
                            Self.spacingLength($0, em: style.size, rem: baseSize)
                        } ?? 0
                        return points.isFinite ? min(max(0, points), baseSize * 5) : 0
                    }
                    return .init(top: side("top"), right: side("right"), bottom: side("bottom"), left: side("left"))
                }
                var boxed = insideFlowBox.contains(parent)
                if !element.range.isEmpty, ["div", "aside", "section", "blockquote"].contains(element.name),
                   display == "block" || (display == nil && element.isBlock) {
                    let color = EBookCSSColor.resolve(declarations["background-color"])
                    let borders = EBookBoxBorder.resolve(declarations) {
                        (style.size, EBookCSSColor.resolve(declarations["color"] ?? style.color))
                    }
                    if color.map({ $0.alpha > 0 }) == true || borders.values.contains(where: { $0.visibleWidth > 0 }) {
                        let padding = insets("padding")
                        let margin = insets("margin")
                        let widths = EBookBoxBorder.insets(for: borders)
                        flowBoxes[element.path] = .init(background: color, borders: borders,
                            padding: padding, margin: margin,
                            left: inherited.boxLeft + margin.left, right: inherited.boxRight + margin.right)
                        style.boxLeft += margin.left + padding.left + widths.left
                        style.boxRight += margin.right + padding.right + widths.right
                        boxed = true
                    }
                } else if boxed, Self.paragraphNames.contains(element.name) || display == "block" {
                    let margin = insets("margin")
                    style.boxLeft += margin.left
                    style.boxRight += margin.right
                    if declarations["margin-top"] != nil { style.marginBefore = margin.top }
                    if declarations["margin-bottom"] != nil { style.marginAfter = margin.bottom }
                }
                if boxed {
                    insideFlowBox.insert(element.path)
                    if element.name == "br", let offset = element.range.last, source.character(at: offset) == 0x0a {
                        flowBoxLineBreaks.insert(offset)
                    }
                    if let color = declarations["color"], EBookCSSColor.resolve(color) != nil { style.color = color }
                }
            }
            if !chapter.fixedMarkup, !hidden.contains(element.path), !element.range.isEmpty,
               style.mode == .horizontal, style.direction != .rightToLeft,
               element.name == "li", display == nil || display == "list-item",
               let list = chapter.element(at: parent), list.name == "ul" {
                let kind = declarations["list-style-type"] ?? stylesheet.declarations(for: list)["list-style-type"] ?? "disc"
                if let marker = ["disc": "•", "circle": "◦", "square": "▪"][kind.lowercased()] {
                    listMarkers[element.path] = marker
                    let width = style.size
                    style.listMarkerWidth = width
                    style.listInset += width
                }
            }
            if element.name == "body" || element.path.isEmpty { documentMode = style.mode }
            styles[element.path] = style
            if !chapter.fixedMarkup, element.name == "table" {
                tableAxes[element.path] = EBookTableAxes(mode: style.mode, rightToLeft: style.direction == .rightToLeft)
            }
            if tableAxes[element.path] != nil || tableContent.contains(parent) { tableContent.insert(element.path) }
            if style.combination != nil {
                combinationScopes[element.path] = style.combination == inherited.combination
                    ? combinationScopes[parent] ?? element.path : element.path
            }
            if !chapter.fixedMarkup, !hidden.contains(element.path), element.namespace != EBookMarkup.svgNamespace,
               display == "block" || (display != "inline" && element.isBlock) {
                func forcesPage(_ property: String) -> Bool {
                    guard let value = declarations[property]?.lowercased() else { return false }
                    return ["page", "always", "left", "right", "recto", "verso"].contains(value)
                }
                let before = forcesPage("break-before")
                let after = forcesPage("break-after")
                if before || after { pageBreaks[element.path] = (before, after) }
            }
            if display == "block" || Self.paragraphNames.contains(element.name) { paragraphPaths.insert(element.path) }
            if !chapter.fixedMarkup, documentMode == .horizontal, display != "none",
               declarations["float"].map({ $0 == "none" }) ?? true,
               element.isBlock || display == "block" || element.name == "br",
               let clear = declarations["clear"] ?? (element.name == "br" ? element.attributes["clear"] : nil) {
                clearances[element.path] = clear
            }
            if !chapter.fixedMarkup, documentMode == .horizontal, display == "block", !element.isBlock,
               !element.range.isEmpty, element.image == nil, !element.isFormula, element.auxiliaryText == nil {
                for offset in [element.range.lowerBound, element.range.upperBound]
                    where offset > 0 && offset < source.length
                    && source.character(at: offset - 1) != 0x0a && source.character(at: offset) != 0x0a {
                    blockBreaks.insert(offset)
                }
            }
            if !chapter.fixedMarkup, documentMode != .horizontal, !element.range.isEmpty, style.mode == .horizontal,
               display == "block" || (display == nil && element.isBlock) {
                let scale = CGFloat(min(max(appearance.textSize, LayoutAppearance.textSizes.lowerBound), LayoutAppearance.textSizes.upperBound)) / 100
                horizontalCandidates.append(.init(element: element, width: declarations["width"], minWidth: declarations["min-width"],
                                                   maxWidth: declarations["max-width"], em: style.size * scale))
            }
            if element.name == "body", bodyStyle == nil { bodyStyle = style }
        }
        let documentStyle = bodyStyle ?? styles[[]] ?? initialStyle
        let mode = documentStyle.mode
        writingMode = mode
        self.listMarkers = listMarkers
        self.flowBoxes = flowBoxes
        self.flowBoxLineBreaks = flowBoxLineBreaks
        authoredBlockBreaks = blockBreaks.sorted()
        authoredPageBreaks = pageBreaks
        floatClearances = clearances
        var blocks: [HorizontalBlock] = []
        if !chapter.fixedMarkup, writingMode != .horizontal {
            for item in horizontalCandidates where blocks.last.map({ $0.element.range.upperBound <= item.element.range.lowerBound }) ?? true {
                blocks.append(item)
            }
        }
        horizontalBlocks = blocks
        self.tableAxes = tableAxes
        var horizontalPaths = Set(blocks.map(\.element.path))
        var modeByPath = Dictionary<[Int], EBookWritingMode>(minimumCapacity: chapter.elements.count)
        var defaults = textAttributes(for: documentStyle, mode: writingMode)
        if chapter.fixedMarkup { defaults[Self.localWritingMode] = writingMode.rawValue }
        defaultAttributes = defaults
        let output = NSMutableAttributedString(string: chapter.text.string, attributes: defaults)
        let definitionOutput = NSMutableAttributedString(string: chapter.fixedMarkup ? chapter.svgDefinitionText.string : "",
                                                         attributes: defaults)
        var imageParagraphs: [[Int]: ImageParagraph] = [:]
        // Reuse the resolved styles. Only previously visited parents have a run mode,
        // so the root still compares against the document defaults, not its own style.
        for element in chapter.elements {
            try Task.checkCancellation()
            guard let style = styles[element.path] else { throw PublicationReadError.invalidPackage }
            let parentPath = Array(element.path.dropLast())
            let inheritedMode = modeByPath[parentPath]
            let parent = inheritedMode == nil ? documentStyle : styles[parentPath] ?? documentStyle
            if horizontalPaths.contains(parentPath) { horizontalPaths.insert(element.path) }
            let local = chapter.fixedMarkup || tableContent.contains(element.path)
            let runMode = local ? style.mode : horizontalPaths.contains(element.path) ? .horizontal : writingMode
            let parentMode = inheritedMode ?? writingMode
            modeByPath[element.path] = runMode
            if !chapter.fixedMarkup, element.image != nil || element.name == "img",
               let path = Self.paragraphPath(for: element, paragraphs: paragraphPaths),
               path != element.path, let block = chapter.element(at: path), let paragraph = styles[path] {
                imageParagraphs[element.path] = ImageParagraph(path: path, style: resolvedParagraph(for: paragraph),
                                                              isImageOnly: block.range.isEmpty)
            }
            let definitionRange = chapter.fixedMarkup ? element.svgDefinitionRange : nil
            if definitionRange != nil || (!element.range.isEmpty && (style != parent || runMode != parentMode)) {
                let enclosing = Self.paragraphStyle(for: element, in: styles, paragraphs: paragraphPaths)
                var attributes = textAttributes(for: style, mode: runMode, enclosing: enclosing)
                if local || horizontalPaths.contains(element.path) { attributes[Self.localWritingMode] = runMode.rawValue }
                let target = definitionRange == nil ? output : definitionOutput
                let range = NSRange(definitionRange ?? element.range)
                if parent.suppressesKerning(in: parentMode) || parent.letterSpacing != nil {
                    for key in [Self.kernAttribute, Self.trackingAttribute] where attributes[key] == nil {
                        target.removeAttribute(key, range: range)
                    }
                }
                if definitionRange == nil, element.name == "foreignobject" {
                    target.removeAttribute(Self.svgPaint, range: range)
                    target.removeAttribute(Self.svgBaselineOffset, range: range)
                    target.removeAttribute(Self.svgOrientation, range: range)
                }
                target.addAttributes(attributes, range: range)
            }
        }
        self.imageParagraphs = imageParagraphs
        let wordSpacings = styles.compactMapValues { $0.wordSpacing == 0 ? nil : $0.wordSpacing }
        try Self.applyWordSpacing(to: output, source: chapter.text, spacings: wordSpacings, scale: textScale)
        try Self.applyWordSpacing(to: definitionOutput, source: chapter.svgDefinitionText, spacings: wordSpacings, scale: textScale)
        let verticalForms = NSAttributedString.Key(TextAttribute.verticalForms as String)
        var horizontalRanges: [Range<Int>] = []
        var hasVertical = false
        if chapter.fixedMarkup || writingMode != .horizontal || tableAxes.values.contains(where: \.vertical) {
            output.enumerateAttributes(in: NSRange(location: 0, length: output.length)) { values, range, _ in
                // SVG uses author coordinates and its own run orientation below.
                if values[verticalForms] as? Bool == true, values[Self.svgOrientation] == nil { hasVertical = true }
                else { horizontalRanges.append(range.location..<(range.location + range.length)) }
            }
        }
        // Share resources across annotations. In particular, avoid copying an
        // embedded font for every reading or upright number in the chapter.
        let inlineFonts: HBFonts?
        if appearance.textBackend == .harfBuzz, !chapter.rubyReadings.isEmpty || !combinationScopes.isEmpty {
            let sample = NSMutableAttributedString(attributedString: output)
            for reading in chapter.rubyReadings {
                let style = output.attributes(at: reading.base.lowerBound, effectiveRange: nil)
                sample.append(NSAttributedString(string: reading.text.string, attributes: style))
            }
            inlineFonts = try EBookHBText(sample, embedded: embedded.resources, mode: .horizontal).fonts
        } else { inlineFonts = nil }
        rubyGroups = try chapter.rubyReadings.map { reading in
            try Task.checkCancellation()
            let start = reading.base.lowerBound
            let baseFont = EBookFont.read(output, at: start)!
            let readingSize = max(4, baseFont.size * 0.48)
            let font = baseFont.resized(readingSize)
            let vertical = output.attribute(verticalForms, at: start, effectiveRange: nil) as? Bool == true
            var attributes: [NSAttributedString.Key: Any] = [
                .init(TextAttribute.foregroundColor as String): Self.foreground(appearance.theme),
                verticalForms: vertical
            ]
            font.apply(to: &attributes)
            attributes[Self.fontFamily] = output.attribute(Self.fontFamily, at: start, effectiveRange: nil)
            let annotation = NSMutableAttributedString(string: reading.text.string, attributes: attributes)
            #if !EBOOK_HB_ONLY
            Self.applyFontFallbacks(to: annotation)
            #endif
            let line = try EBookLayout.inlineLine(annotation, mode: vertical ? .verticalRightToLeft : .horizontal, fonts: inlineFonts)
            return Ruby(source: reading, line: line,
                        baseAscent: baseFont.ascent, readingSize: readingSize)
        }
        #if !EBOOK_HB_ONLY
        Self.applyFontFallbacks(to: output)
        Self.applyFontFallbacks(to: definitionOutput)
        #endif
        try Task.checkCancellation()
        if hasVertical { Self.orientVerticalRuns(in: output, excluding: horizontalRanges) }
        combinedText = if hasVertical, !combinationScopes.isEmpty {
            try Self.combineText(in: output, source: chapter.text, styles: styles, scopes: combinationScopes, excluding: horizontalRanges, fonts: inlineFonts)
        } else { [] }
        if chapter.fixedMarkup {
            Self.formatSVGVerticalForms(in: output)
            Self.formatSVGVerticalForms(in: definitionOutput)
        }
        usesHB = appearance.textBackend == .harfBuzz
        embeddedFonts = usesHB ? embedded.resources : []
        attributed = NSAttributedString(attributedString: output)
        svgDefinitionText = NSAttributedString(attributedString: definitionOutput)
        // Reflowable text never instantiates SVG definitions. Release the style table here.
        guard chapter.fixedMarkup else {
            svgTextInstance = { _, _, _ in nil }
            return
        }
        // A text instance inherits from <use>. Its stylesheet selectors are scoped to the referenced subtree.
        var instanceChildren: [[Int]: [EBookChapter.Element]]?
        svgTextInstance = { instance, root, content in
            let range = root.svgDefinitionRange ?? root.range
            guard !range.isEmpty else { return nil }
            func ellipsis(for style: Style) -> NSAttributedString {
                var attributes = textAttributes(for: style, mode: style.mode)
                let vertical = style.mode != .horizontal
                if vertical { attributes[Self.svgOrientation] = "upright" }
                let token = NSMutableAttributedString(string: vertical ? "⋮" : "…", attributes: attributes)
                #if !EBOOK_HB_ONLY
                Self.applyFontFallbacks(to: token)
                #endif
                if vertical { Self.formatSVGVerticalForms(in: token) }
                return token
            }
            guard let instance else {
                guard content == .ellipsis, let style = styles[root.path] else { return nil }
                return ellipsis(for: style)
            }
            let definition = root.svgDefinitionRange != nil
            let instanceRoot: [Int]
            let variables: EBookCSS.Variables
            let hostStyle: Style
            switch instance {
            case .clip(let host):
                instanceRoot = root.path
                variables = stylesheet.computedVariables(for: host)
                hostStyle = styles[host.path] ?? initialStyle
            case let .use(path, ancestors, inheritedVariables):
                instanceRoot = path
                variables = inheritedVariables
                hostStyle = ancestors.reduce(initialStyle) { inherited, ancestor in
                    var style = resolve(ancestor.element, declarations: ancestor.declarations, inherited: inherited)
                    style.language = ancestor.element.language ?? inherited.language
                    return style
                }
            }
            if content == .ellipsis {
                let declarations = stylesheet.svgDeclarations(for: root, instanceRoot: instanceRoot, instanceVariables: variables)
                return ellipsis(for: resolve(root, declarations: declarations, inherited: hostStyle))
            }
            let original = definition ? chapter.svgDefinitionText : chapter.text
            let result = NSMutableAttributedString(string: (original.string as NSString).substring(with: NSRange(range)))
            if instanceChildren == nil {
                instanceChildren = Dictionary(grouping: chapter.elements.dropFirst()) { Array($0.path.dropLast()) }
            }
            var wordSpacings: [[Int]: CGFloat] = [:]
            func format(_ element: EBookChapter.Element, inherited: Style, paragraph: Style?) throws {
                try Task.checkCancellation()
                let span = definition ? element.svgDefinitionRange ?? 0..<0 : element.range
                guard !span.isEmpty else { return }
                let values = stylesheet.svgDeclarations(for: element, instanceRoot: instanceRoot, instanceVariables: variables)
                var style = resolve(element, declarations: values, inherited: inherited)
                style.language = element.attributes["xml:lang"] ?? element.attributes["lang"] ?? inherited.language
                if style.wordSpacing != 0 { wordSpacings[element.path] = style.wordSpacing }
                let attributes = textAttributes(for: style, mode: style.mode, enclosing: paragraph)
                result.setAttributes(attributes, range: NSRange(location: span.lowerBound - range.lowerBound, length: span.count))
                for child in instanceChildren?[element.path] ?? [] {
                    try format(child, inherited: style, paragraph: paragraph ?? style)
                }
            }
            try format(root, inherited: hostStyle, paragraph: nil)
            try Self.applyWordSpacing(to: result, source: original, offset: range.lowerBound, spacings: wordSpacings, scale: textScale)
            #if !EBOOK_HB_ONLY
            Self.applyFontFallbacks(to: result)
            #endif
            try Task.checkCancellation()
            Self.formatSVGVerticalForms(in: result)
            return result
        }
    }

    /**
     * @brief 查询指定 UTF-16 偏移处覆盖的局部书写模式（如内嵌横排块或直排表格）。
     *
     * @param offset `attributed` 中的零基 UTF-16 偏移量。
     * @return 局部覆盖的书写模式；若沿用文档默认模式或偏移非法则返回 `nil`。
     */
    func localTextMode(at offset: Int) -> EBookWritingMode? {
        guard offset >= 0, attributed.length > 0,
              let value = attributed.attribute(Self.localWritingMode, at: min(offset, attributed.length - 1),
                                               effectiveRange: nil) as? String else { return nil }
        return EBookWritingMode(rawValue: value)
    }

    /**
     * @brief 使用指定位置处的周围文字样式构造图像替代文本（`alt`）的属性字符串，并执行字体回退与竖排定向。
     *
     * @param value 替代文本内容。
     * @param offset 图像占位符在 `attributed` 中的 UTF-16 偏移。
     * @param mode 可选的显式书写模式；为 `nil` 时沿用文档书写模式。
     * @return 已应用样式与回退的可变属性字符串。
     */
    func imageAlternative(_ value: String, at offset: Int, mode: EBookWritingMode? = nil) -> NSMutableAttributedString {
        var style = attributed.length == 0 ? defaultAttributes
            : attributed.attributes(at: min(offset, attributed.length - 1), effectiveRange: nil)
        style.removeValue(forKey: Self.verticalDescenderLift)
        let vertical = (mode ?? writingMode) != .horizontal
        style[.init(TextAttribute.verticalForms as String)] = vertical
        let text = NSMutableAttributedString(string: value, attributes: style)
        #if !EBOOK_HB_ONLY
        Self.applyFontFallbacks(to: text)
        #endif
        if vertical { Self.orientVerticalRuns(in: text) }
        return text
    }

    /**
     * @brief 字体解析缓存键，唯一标识字号、字体族序列、粗斜体、嵌入开关及 OpenType 特性组合。
     */
    private struct ResolvedFamily {
        let primary: EBookFont
        #if !EBOOK_HB_ONLY
        let cascade: FontFamily?
        #endif
    }

    private struct FontKey: Hashable {
        /// @brief 缩放后的字号（点）。
        let size: CGFloat
        /// @brief 按优先级排列的字体族名称列表。
        let families: [String]
        /// @brief 是否粗体。
        let bold: Bool
        /// @brief 是否斜体。
        let italic: Bool
        /// @brief 是否允许优先匹配出版物内嵌 `@font-face` 字体。
        let useEmbeddedFonts: Bool
        /// @brief 合并后的 OpenType 字体特性开关字典。
        let features: [String: Int]
    }

    /**
     * @brief 字体回退链中的单个候选字面及其有效 Unicode 字符集覆盖范围。
     */
    #if !EBOOK_HB_ONLY
    private struct FontChoice {
        /// @brief 候选 Core Text 字体对象。
        let font: CTFont
        /// @brief 该字面实际覆盖且受 `unicode-range` 约束后的字符集。
        let coverage: CharacterSet
        /// @brief 是否受 `unicode-range` 或音标子集限制。
        let restricted: Bool
        /// @brief 该字面的覆盖范围是否包含空格字符（用于决定能否作为行度量主字面）。
        let providesSpaceMetrics: Bool
        /// @brief 是否源自出版物内嵌字体文件。
        let embedded: Bool

        /**
         * @brief 从指定字体和可选字符集限制构造候选字面。
         *
         * @param font 候选 `CTFont`。
         * @param range 可选的 `unicode-range` 覆盖字符集限制。
         * @param embedded 是否为出版物嵌入字体，默认为 `false`。
         */
        init(_ font: CTFont, restricting range: CharacterSet? = nil, embedded: Bool = false) {
            let provided = CTFontCopyCharacterSet(font) as CharacterSet
            self.font = font
            coverage = range.map(provided.intersection) ?? provided
            restricted = range != nil
            providesSpaceMetrics = range?.contains(" ") ?? true
            self.embedded = embedded
        }
    }

    /**
     * @brief 已解析的字体族对象，封装带级联表的主字体与用于逐字簇精准回退的候选字面列表。
     */
    private final class FontFamily {
        /// @brief 附加了系统级联表的首选 `CTFont`。
        let primary: CTFont
        /// @brief 按作者声明顺序排列的全部候选字面（含受限子集字体）。
        let choices: [FontChoice]
        /// @brief 未附带级联表的原始行度量主字面，用于比对复用。
        let primaryFace: CTFont
        /// @brief 当主字面为子集字体且候选链未覆盖某字簇时的系统兜底字体。
        let systemFallback: CTFont?

        /**
         * @brief 初始化字体族回退描述。
         *
         * @param primary 带有级联描述符的首选字体。
         * @param primaryFace 对应的原始主字面，默认与 `primary` 相同。
         * @param choices 完整候选字面列表，默认为空。
         * @param systemFallback 可选的系统兜底字体，默认为 `nil`。
         */
        init(primary: CTFont, primaryFace: CTFont? = nil, choices: [FontChoice] = [], systemFallback: CTFont? = nil) {
            self.primary = primary
            self.primaryFace = primaryFace ?? primary
            self.choices = choices
            self.systemFallback = systemFallback
        }
    }
    #endif

    /// @brief 关联字符区间到其 `FontFamily` 对象的自定义属性键，供延迟字簇回退阶段使用。
    private static let fontFamily = NSAttributedString.Key("SynomancerEPUBFontFamily")

    /**
     * @brief 管理章节 `@font-face` 嵌入字体的按需加载、字节预算限制与描述符缓存。
     */
    private struct EmbeddedFonts {
        /// @brief 按小写字体族名分组的 `@font-face` 声明列表（按样式表倒序以实现后声明优先）。
        let faces: [String: [EBookCSS.FontFace]]
        /// @brief 出版物字体二进制读取接口。
        let publication: (any LayoutPublication)?
        private struct Binding: Hashable {
            let path: String
            let range: CharacterSet?
        }
        private var aliases: [Binding: String] = [:]
        private var hbResources: [String: HBFonts] = [:]
        private var attempted = Set<String>()

        mutating func hbFont(_ key: FontKey) -> EBookHBFont {
            var names: [String] = []
            var features = key.features
            var primary: HBFonts?
            for family in key.families where !family.isEmpty {
                if key.useEmbeddedFonts, let candidates = faces[family.lowercased()] {
                    func distance(_ face: EBookCSS.FontFace) -> Int {
                        (face.italic == key.italic ? 0 : 2) + (face.bold == key.bold ? 0 : 1)
                    }
                    for face in candidates.sorted(by: { distance($0) < distance($1) }) {
                        for ref in face.sources {
                            if attempted.insert(ref.path).inserted, remainingBytes > 0, !Task.isCancelled,
                               let data = try? publication?.fontData(for: ref, limit: min(LayoutResourceLimit.bytes, remainingBytes)) {
                                remainingBytes -= data.count
                                hbResources[ref.path] = try? HBSystemFonts.shared.embedded(data)
                            }
                            guard let fonts = hbResources[ref.path] else { continue }
                            if names.isEmpty {
                                primary = fonts
                                features = face.features.merging(features) { _, value in value }
                            }
                            let binding = Binding(path: ref.path, range: face.unicodeRange)
                            let alias = aliases[binding] ?? UUID().uuidString
                            if aliases[binding] == nil {
                                aliases[binding] = alias
                                resources.append(fonts.assigning(family: alias, unicodeRange: face.unicodeRange))
                            }
                            names.append(alias)
                            break
                        }
                    }
                }
                switch family.lowercased() {
                case "serif": names.append("Georgia")
                case "sans-serif", "system-ui": names.append("Helvetica Neue")
                case "monospace": names.append("Menlo")
                default: names.append(family)
                }
            }
            if names.isEmpty || (primary == nil && !names.contains(where: { !HBSystemFonts.shared.matches($0).isEmpty })) {
                names.append("Georgia")
            }
            let fonts = primary ?? (try? HBSystemFonts.shared.fonts(for: "", families: names))
            return EBookHBFont(families: names, size: key.size, bold: key.bold, italic: key.italic, features: features,
                               metrics: try? fonts?.metrics(families: names, bold: key.bold, italic: key.italic))
        }

        #if !EBOOK_HB_ONLY
        private var descriptors: [String: [CTFontDescriptor]] = [:]
        #endif
        private(set) var resources: [HBFonts] = []
        /// @brief 单次排版允许加载的嵌入字体剩余字节预算（初始 64 MiB）。
        private var remainingBytes = 64 * 1024 * 1024

        /**
         * @brief 初始化嵌入字体加载器。
         *
         * @param faces 样式表解析得到的 `@font-face` 列表。
         * @param publication 可选的出版物字体数据提供者。
         */
        init(faces: [EBookCSS.FontFace], publication: (any LayoutPublication)?) {
            self.faces = Dictionary(grouping: faces.reversed()) { $0.family.lowercased() }
            self.publication = publication
        }

        /**
         * @brief 按字体族名与粗斜体/特性键查找并实例化最匹配的嵌入字体候选列表。
         *
         * @param family 目标字体族名称。
         * @param key 当前请求的字体特征键。
         * @return 匹配的 `FontChoice` 数组；无对应声明或无法加载时返回 `nil`。
         */
        #if !EBOOK_HB_ONLY
        mutating func fonts(for family: String, key: FontKey) -> [FontChoice]? {
            guard let candidates = faces[family.lowercased()] else { return nil }
            func distance(_ face: EBookCSS.FontFace) -> Int {
                (face.italic == key.italic ? 0 : 2) + (face.bold == key.bold ? 0 : 1)
            }
            let segmented = candidates.contains { $0.unicodeRange != nil }
            var selectedDistance: Int?
            var selected: [FontChoice] = []
            for face in candidates.sorted(by: { distance($0) < distance($1) }) {
                let score = distance(face)
                if let selectedDistance, selectedDistance != score { break }
                for reference in face.sources {
                    let available = load(reference)
                    guard !available.isEmpty else { continue }
                    let fonts = available.map { CTFontCreateWithFontDescriptor($0, key.size, nil) }
                    let font = fonts.first { font in
                        let traits = CTFontGetSymbolicTraits(font)
                        return traits.contains(.boldTrait) == face.bold && traits.contains(.italicTrait) == face.italic
                    } ?? fonts[0]
                    let features = face.features.merging(key.features) { _, authored in authored }
                    let styled = EBookTypography.settingFeatures(features, on: font)
                    let choice = FontChoice(styled, restricting: face.unicodeRange, embedded: true)
                    if !segmented { return [choice] }
                    selectedDistance = score
                    if !choice.coverage.isEmpty { selected.append(choice) }
                    break
                }
            }
            return selectedDistance == nil ? nil : selected
        }

        /**
         * @brief 在字节预算内从出版物加载单个字体文件并创建进程内非注册字体描述符。
         *
         * @param reference 字体资源的出版物引用。
         * @return 解析得到的 `CTFontDescriptor` 数组（失败或超限时缓存并返回空数组）。
         */
        private mutating func load(_ reference: EBookReference) -> [CTFontDescriptor] {
            if let cached = descriptors[reference.path] { return cached }
            var result: [CTFontDescriptor] = []
            if remainingBytes > 0, !Task.isCancelled,
               let data = try? publication?.fontData(for: reference, limit: min(LayoutResourceLimit.bytes, remainingBytes)) {
                remainingBytes -= data.count
                // The descriptor retains its font data, scoped to the layout without registration.
                result = (CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor]) ?? []
            }
            descriptors[reference.path] = result
            return result
        }
        #endif
    }

    /// @brief 作为段落度量容器的块级 HTML 及 SVG 流动文本标签名集合。
    private static let paragraphNames: Set<String> = ["body", "p", "div", "aside", "li", "dt", "dd", "td", "th", "pre",
        "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "figcaption", "section", "article",
        "flowroot", "flowdiv", "flowpara", "flowregionbreak"]

    /**
     * @brief 沿祖先链向上查找包围指定元素的最近段落级元素样式。
     *
     * @param element 目标章节元素。
     * @param styles 元素路径到已解析样式的映射表。
     * @param paragraphs 被认定为段落容器的元素路径集合。
     * @return 最近外层段落元素的样式；若未找到则返回 `nil`。
     */
    private static func paragraphStyle(for element: EBookChapter.Element, in styles: [[Int]: Style],
                                       paragraphs: Set<[Int]>) -> Style? {
        paragraphPath(for: element, paragraphs: paragraphs).flatMap { styles[$0] }
    }

    private static func paragraphPath(for element: EBookChapter.Element, paragraphs: Set<[Int]>) -> [Int]? {
        var path = element.path
        while true {
            if paragraphs.contains(path) { return path }
            guard !path.isEmpty else { return nil }
            path.removeLast()
        }
    }

    /**
     * @brief 缓存特定字体下单个拉丁小写字符降部抬升量的查找键。
     */
    private struct LatinGlyph: Hashable {
        /// @brief 字体对象标识符。
        let font: ObjectIdentifier
        /// @brief 拉丁字符的 UTF-16 码元。
        let scalar: UInt16
    }

    /**
     * @brief 在竖排文本中扫描并构建所有符合 `text-combine-upright` 规则的纵中横合成单元。
     *
     * @param attributed 已设置样式与回退字体的章节属性字符串。
     * @param source 章节源文本对象（提供纯文本片段及其所属元素路径）。
     * @param styles 元素路径到已解析样式的映射表。
     * @param scopes 启用纵中横的元素路径到其合并作用域根路径的映射表。
     * @param horizontal 应跳过的横排区间列表（有序）。
     * @return 生成的 `CombinedText` 单元数组。
     * @throws 当任务被取消时抛出 `CancellationError`。
     */
    private static func combineText(in attributed: NSAttributedString, source: EBookText,
                                    styles: [[Int]: Style], scopes: [[Int]: [Int]], excluding horizontal: [Range<Int>],
                                    fonts: HBFonts?) throws -> [CombinedText] {
        let text = source.string as NSString
        let runs = source.plainTextRuns()
        let owners = runs.map { Array($0.path.dropLast()) }
        func isDigit(_ offset: Int) -> Bool { (0x30...0x39).contains(text.character(at: offset)) }
        var groups: [CombinedText] = []
        var excluded = 0
        for index in runs.indices {
            try Task.checkCancellation()
            let owner = owners[index]
            guard let rule = styles[owner]?.combination, let scope = scopes[owner] else { continue }
            let range = runs[index].range
            while excluded < horizontal.count, horizontal[excluded].upperBound <= range.lowerBound { excluded += 1 }
            if excluded < horizontal.count, horizontal[excluded].overlaps(range) { continue }
            let joinedBefore = index > 0 && runs[index - 1].range.upperBound == range.lowerBound && scopes[owners[index - 1]] == scope
            let joinedAfter = index + 1 < runs.count && runs[index + 1].range.lowerBound == range.upperBound && scopes[owners[index + 1]] == scope
            switch rule {
            case .all:
                // A horizontal composition cannot cross an inline box or paragraph boundary.
                guard !joinedBefore, !joinedAfter else { continue }
                var start = range.lowerBound
                for end in range.lowerBound...range.upperBound where end == range.upperBound || text.character(at: end) == 0x0a {
                    var lower = start
                    var upper = end
                    let blanks: Set<UInt16> = [0x09, 0x0c, 0x0d, 0x20]
                    while lower < upper, blanks.contains(text.character(at: lower)) { lower += 1 }
                    while upper > lower, blanks.contains(text.character(at: upper - 1)) { upper -= 1 }
                    if let item = try combinedLine(in: attributed, range: lower..<upper, fonts: fonts) { groups.append(item) }
                    start = end + 1
                }
            case .digits(let limit):
                var offset = range.lowerBound
                while offset < range.upperBound {
                    let start = offset
                    let digit = isDigit(offset)
                    repeat { offset += 1 } while offset < range.upperBound && isDigit(offset) == digit
                    guard digit, offset - start <= limit,
                          !(start == range.lowerBound && joinedBefore && isDigit(start - 1)),
                          !(offset == range.upperBound && joinedAfter && isDigit(offset)) else { continue }
                    if let item = try combinedLine(in: attributed, range: start..<offset, fonts: fonts) { groups.append(item) }
                }
            }
        }
        return groups
    }

    /**
     * @brief 将指定范围的竖排片段以横排形式构造成单个 `CombinedText` 单元并计算压缩缩放与居中偏移。
     *
     * @param attributed 章节属性字符串。
     * @param range 待合成文本的 UTF-16 范围。
     * @return 构建成功的 `CombinedText`；范围为空或字形墨迹边界无效时返回 `nil`。
     */
    private static func combinedLine(in attributed: NSAttributedString, range: Range<Int>, fonts: HBFonts?) throws -> CombinedText? {
        guard !range.isEmpty else { return nil }
        let text = NSMutableAttributedString(attributedString: attributed.attributedSubstring(from: NSRange(range)))
        let em = EBookFont.read(text, at: 0)!.size
        let full = NSRange(location: 0, length: text.length)
        for key in [TextAttribute.kern, TextAttribute.tracking, TextAttribute.paragraphStyle, TextAttribute.underlineStyle,
                    TextAttribute.underlineColor] {
            text.removeAttribute(.init(key as String), range: full)
        }
        text.removeAttribute(.ebookHBParagraph, range: full)
        // A horizontal cell does not use the optical lift applied to sideways vertical runs.
        text.removeAttribute(verticalDescenderLift, range: full)
        text.addAttribute(.init(TextAttribute.verticalForms as String), value: false, range: full)
        let line = try EBookLayout.inlineLine(text, mode: .horizontal, fonts: fonts)
        let (advance, ink) = try line.horizontalInk()
        guard advance.isFinite, advance > 0, !ink.isEmpty, !ink.isInfinite else { return nil }
        let left = min(0, ink.minX)
        let right = max(advance, ink.maxX)
        let scale = CGSize(width: min(1, em / (right - left)), height: min(1, em / ink.height))
        let origin = CGPoint(x: -(left + right) * scale.width / 2, y: ink.midY * scale.height)
        return .init(source: range, string: text.string, line: line, em: em, origin: origin, scale: scale)
    }

    /**
     * @brief 为竖排文本中的拉丁、希伯来与阿拉伯字符关闭竖排直立字形属性（使其侧放），并为降部小写字母添加光学抬升属性。
     *
     * @param text 待原地调整的可变属性字符串。
     * @param horizontal 应强制保持非竖排字形的横排区间列表。
     */
    private static func orientVerticalRuns(in text: NSMutableAttributedString, excluding horizontal: [Range<Int>] = []) {
        // Core Text draws vertical forms upright. Keep common Latin, Hebrew and Arabic
        // runs sideways while leaving East Asian vertical variants and emoji upright.
        let key = NSAttributedString.Key(TextAttribute.verticalForms as String)
        #if !EBOOK_HB_ONLY
        let fontKey = NSAttributedString.Key(TextAttribute.font as String)
        var lifts: [LatinGlyph: CGFloat] = [:]
        #endif
        var start: Int?
        var offset = 0
        var excluded = 0
        for character in text.string {
            let scalar = character.unicodeScalars.first?.value ?? 0
            let length = character.utf16.count
            while excluded < horizontal.count, horizontal[excluded].upperBound <= offset { excluded += 1 }
            let isHorizontal = excluded < horizontal.count && horizontal[excluded].contains(offset)
            let sideways = !isHorizontal && character != "\n" && ((0x20...0x024f).contains(scalar) || (0x0590...0x08ff).contains(scalar))
            if sideways, start == nil { start = offset }
            else if !sideways, let lower = start {
                text.addAttribute(key, value: false, range: NSRange(lower..<offset))
                start = nil
            }
            // Move the whole grapheme so a decomposed accent follows its base glyph.
            #if !EBOOK_HB_ONLY
            if !isHorizontal, (0x61...0x024f).contains(scalar), character.isLowercase,
               let value = text.attribute(fontKey, at: offset, effectiveRange: nil) {
                let font = value as! CTFont
                let glyph = LatinGlyph(font: ObjectIdentifier(font), scalar: UInt16(scalar))
                let lift = lifts[glyph] ?? Self.descenderLift(glyph.scalar, font: font)
                lifts[glyph] = lift
                if lift > 0 {
                    text.addAttribute(verticalDescenderLift, value: lift, range: NSRange(location: offset, length: length))
                }
            }
            #endif
            offset += length
        }
        if let start { text.addAttribute(key, value: false, range: NSRange(start..<offset)) }
        for range in horizontal { text.addAttribute(key, value: false, range: NSRange(range)) }
    }

    /// @brief Core Text 字偶距（`TextAttribute.kern`）属性键。
    private static let kernAttribute = NSAttributedString.Key(TextAttribute.kern as String)
    /// @brief Core Text 字符追踪间距（`TextAttribute.tracking`）属性键。
    private static let trackingAttribute = NSAttributedString.Key(TextAttribute.tracking as String)

    /**
     * @brief 将各元素声明的 `word-spacing` 间距增量叠加到文本中的所有空白字符位置。
     *
     * @param text 待原地写入字距属性的可变属性字符串。
     * @param source 对应的源文本对象（用于将空白字符映射回其真实源属元素）。
     * @param offset `text` 在 `source` 中的起始 UTF-16 偏移量，默认为 `0`。
     * @param spacings 元素路径到非零 `word-spacing` 点值的映射表。
     * @param scale 当前阅读外观的字号缩放比例。
     * @throws 当任务被取消时抛出 `CancellationError`。
     */
    private static func applyWordSpacing(to text: NSMutableAttributedString, source: EBookText, offset: Int = 0,
                                         spacings: [[Int]: CGFloat], scale: CGFloat) throws {
        guard !spacings.isEmpty else { return }
        let string = text.string as NSString
        var start = 0
        while start < string.length {
            try Task.checkCancellation()
            let space = string.rangeOfCharacter(from: wordSpaces, range: NSRange(start..<string.length))
            guard space.location != NSNotFound else { break }
            start = NSMaxRange(space)
            // A collapsed space can be emitted inside the next element while belonging to the preceding source text.
            guard let point = source.sourcePoint(at: offset + space.location, affinity: .after),
                  let spacing = spacings[Array(point.path.dropLast())] else { continue }
            let kern = text.attribute(kernAttribute, at: space.location, effectiveRange: nil) as? CGFloat
            let key = kern == 0 ? trackingAttribute : kernAttribute
            let existing = text.attribute(key, at: space.location, effectiveRange: nil) as? CGFloat ?? 0
            text.addAttribute(key, value: existing + spacing * scale, range: space)
        }
    }

    /**
     * @brief 从 SVG 属性字符串中查询指定偏移处的局部书写模式。
     *
     * @param text SVG 文本属性字符串。
     * @param offset 查询位置的 UTF-16 偏移。
     * @return 解析到的书写模式；越界或未设置时回退为 `.horizontal`。
     */
    static func svgWritingMode(in text: NSAttributedString, at offset: Int) -> EBookWritingMode {
        guard (0..<text.length).contains(offset),
              let mode = text.attribute(localWritingMode, at: offset, effectiveRange: nil) as? String else { return .horizontal }
        return EBookWritingMode(rawValue: mode) ?? .horizontal
    }

    /**
     * @brief 根据 `svgOrientation` 属性为 SVG 竖排文本逐字簇区分原生竖排字形与需手动直立绘制的字形。
     *
     * @param text 待原地设置 `TextAttribute.verticalForms` 与 `svgUprightGlyph` 的可变属性字符串。
     */
    private static func formatSVGVerticalForms(in text: NSMutableAttributedString) {
        let forms = NSAttributedString.Key(TextAttribute.verticalForms as String)
        let source = text.string as NSString
        var changes: [(range: NSRange, native: Bool, upright: Bool)] = []
        text.enumerateAttribute(svgOrientation, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value = value as? String, let orientation = SVGTextOrientation(rawValue: value) else { return }
            if orientation == .sideways {
                changes.append((range, false, false))
                return
            }
            var offset = range.location
            while offset < NSMaxRange(range) {
                let end = min(NSMaxRange(range), NSMaxRange(source.rangeOfComposedCharacterSequence(at: offset)))
                let span = NSRange(offset..<end)
                let character = source.substring(with: span)
                let native = verticalVariants.firstMatch(in: character, range: NSRange(location: 0, length: span.length)) != nil
                let upright = orientation == .upright && !native
                if let last = changes.last, NSMaxRange(last.range) == offset, last.native == native, last.upright == upright {
                    changes[changes.count - 1].range.length += span.length
                } else {
                    changes.append((span, native, upright))
                }
                offset = end
            }
        }
        for change in changes {
            text.addAttribute(forms, value: change.native, range: change.range)
            if change.upright { text.addAttribute(svgUprightGlyph, value: true, range: change.range) }
        }
    }

    /**
     * @brief 计算竖排侧放拉丁小写字母基于实际字形下降深度的光学基线抬升量。
     *
     * @param scalar 拉丁字母 UTF-16 码元。
     * @param font 当前使用的 Core Text 字体。
     * @return 建议抬升点值；无明显下降部时返回 `0`。
     */
    #if !EBOOK_HB_ONLY
    private static func descenderLift(_ scalar: UInt16, font: CTFont) -> CGFloat {
        var character = scalar
        var glyph: CGGlyph = 0
        guard CTFontGetGlyphsForCharacters(font, &character, &glyph, 1), glyph != 0 else { return 0 }
        let bounds = CTFontGetBoundingRectsForGlyphs(font, .horizontal, &glyph, nil, 1)
        let em = CTFontGetSize(font)
        let descent = -bounds.minY
        // Ignore tiny optical overshoots on round letters and keep the optical lift subtle.
        guard descent.isFinite, descent > em * 0.04 else { return 0 }
        return min(descent * 0.75, em * 0.15)
    }
    #endif

    /**
     * @brief 结合元素标签默认样式、SVG 表现属性与 CSS 层叠声明计算单个元素的最终 `Style`。
     *
     * @param element 目标章节元素。
     * @param declarations 该元素匹配到的 CSS 声明字典。
     * @param inherited 从父元素继承而来的样式。
     * @param fixed 当前章节是否为固定版式。
     * @param baseSize 根字号（`rem` 基准点值）。
     * @return 解析完成的元素样式。
     */
    private static func resolvedStyle(for element: EBookChapter.Element, declarations: [String: String],
                                      inherited: Style, fixed: Bool, baseSize: CGFloat) -> Style {
        let svg = fixed && element.namespace == EBookMarkup.svgNamespace
        var style = defaultStyle(for: element, inherited: inherited)
        var values = declarations
        if svg {
            let properties = element.attributes.filter {
                ["font-family", "font-size", "font-style", "font-weight", "font-kerning", "font-feature-settings",
                 "font-variant-ligatures", "direction", "letter-spacing", "word-spacing",
                 "writing-mode", "text-orientation", "glyph-orientation-vertical", "text-decoration",
                 "fill", "fill-opacity", "color", "pointer-events", "visibility"].contains($0.key) || svgStrokeProperties.contains($0.key)
            }
            values = properties.merging(values) { _, new in new }
            style.svgPointerEvents = .resolve(values["pointer-events"], inheriting: inherited.svgPointerEvents)
            style.svgVisible = EBookFixedPage.svgVisibility(values["visibility"], inheriting: inherited.svgVisible)
            for key in ["font-size", "letter-spacing", "word-spacing"] {
                if let value = values[key], Double(value) != nil { values[key] = value + "px" }
            }
            let orientation = values["text-orientation"]?.lowercased()
            let legacy = values["glyph-orientation-vertical"]?.lowercased()
            if let orientation = orientation.flatMap(SVGTextOrientation.init(rawValue:)) {
                style.svgOrientation = orientation
            } else if orientation == "initial" || orientation == "revert" || orientation == "revert-layer" {
                style.svgOrientation = .mixed
            } else if orientation == nil {
                switch legacy {
                case "0", "0deg": style.svgOrientation = .upright
                case "90", "90deg": style.svgOrientation = .sideways
                case "auto", "initial": style.svgOrientation = .mixed
                default: break
                }
            }
            if let fill = values["fill"], fill != "inherit", fill != "unset" {
                style.svgFill = fill == "initial" ? "black" : fill
            } else { style.svgFill = inherited.svgFill ?? "black" }
            style.svgFillOpacity = values["fill-opacity"].flatMap {
                $0 == "unset" ? inherited.svgFillOpacity : EBookFixedPage.svgOpacity($0, inheriting: inherited.svgFillOpacity)
            } ?? inherited.svgFillOpacity
            for key in svgStrokeProperties {
                let value = values[key]
                if value == "initial" || (key == "vector-effect" && value != "inherit") {
                    style.svgStroke[key] = key == "vector-effect" && value == "non-scaling-stroke" ? value : nil
                } else if let value, value != "inherit", value != "unset" {
                    style.svgStroke[key] = value
                }
            }
            style.underline = inherited.underline
        }
        apply(values, to: &style, inherited: inherited, baseSize: baseSize)
        // Reflow flattens nested lists into paragraphs. Carry the list boxes' leading
        // padding so a hanging first line stays inside the column.
        if !fixed, style.mode == .horizontal, ["ol", "ul", "li"].contains(element.name) {
            let edge = style.direction == .rightToLeft ? "padding-right" : "padding-left"
            if let value = values[edge], let padding = spacingLength(value, em: style.size, rem: baseSize),
               padding.isFinite, padding > 0 {
                style.listInset = min(inherited.listInset + padding, baseSize * 6)
            }
        }
        // A hanging paragraph offsets its first line from the leading margin.
        // Keep the margin and negative indent in the same Core Text paragraph coordinates.
        if !fixed, style.mode == .horizontal, style.firstLineIndent < 0,
           Self.paragraphNames.contains(element.name) || values["display"]?.lowercased() == "block" {
            let edge = style.direction == .rightToLeft ? "margin-right" : "margin-left"
            if let value = values[edge], let margin = spacingLength(value, em: style.size, rem: baseSize),
               margin > 0 {
                style.listInset += margin
            }
        }
        if fixed {
            let xmlSpace = element.attributes["xml:space"] ?? element.attributes["{http://www.w3.org/XML/1998/namespace}space"]
            style.svgWhitespace = .resolve(css: values["white-space"], xml: xmlSpace, inherited: inherited.svgWhitespace)
            switch (values["overflow-wrap"] ?? values["word-wrap"])?.lowercased() {
            case "anywhere", "break-word": style.svgWrapPolicy.insert(.emergency)
            case "initial", "normal": style.svgWrapPolicy.remove(.emergency)
            default: break
            }
            switch values["word-break"]?.lowercased() {
            case "break-all":
                style.svgWrapPolicy.remove(.keepAll)
                style.svgWrapPolicy.insert(.breakAll)
            case "keep-all":
                style.svgWrapPolicy.remove(.breakAll)
                style.svgWrapPolicy.insert(.keepAll)
            case "break-word":
                style.svgWrapPolicy.subtract([.keepAll, .breakAll])
                style.svgWrapPolicy.insert(.emergency)
            case "initial", "normal": style.svgWrapPolicy.subtract([.keepAll, .breakAll])
            default: break
            }
        }
        if svg, !EBookMarkup.svgTextRoots.contains(element.name), inherited.svgBaseline.inText { style.mode = inherited.mode }
        if svg, let authoredSize = values["font-size"],
           let size = length(authoredSize, em: inherited.size, rem: baseSize), size > 0, size <= 32_768 {
            style.size = size
        }
        if let spacing = values["letter-spacing"]?.lowercased() {
            if spacing == "normal" || spacing == "initial" { style.letterSpacing = nil }
            else if let points = spacingLength(spacing, em: style.size, rem: baseSize) { style.letterSpacing = points }
        }
        if let spacing = values["word-spacing"]?.lowercased() {
            if spacing == "normal" || spacing == "initial" { style.wordSpacing = 0 }
            else if let points = spacingLength(spacing, em: style.size, rem: baseSize), abs(points) <= 32_768 {
                style.wordSpacing = points
            }
        }
        if fixed, let color = values["color"], EBookCSSColor.resolve(color) != nil { style.color = color }
        return style
    }

    /**
     * @brief 检查 SVG 属性字典中的基线相关属性（`dominant-baseline`、`alignment-baseline`、`baseline-shift`）是否受支持。
     *
     * @param properties 待检查的 SVG/CSS 属性字典。
     * @return 所有已声明基线属性均受支持时返回 `true`。
     */
    static func supportsSVGBaseline(_ properties: [String: String]) -> Bool {
        let defaults = ["inherit", "initial", "unset", "revert", "revert-layer"]
        for name in ["dominant-baseline", "alignment-baseline"] {
            guard let value = properties[name] else { continue }
            if !(defaults.contains(value) || SVGBaseline(value) != nil || (name == "alignment-baseline" && value == "baseline")) {
                return false
            }
        }
        guard let shift = properties["baseline-shift"] else { return true }
        return (defaults + ["baseline", "super", "sub"]).contains(shift)
            || svgShiftInUserUnits(shift) != nil || EBookCSSMeasurement(shift) != nil
    }

    /**
     * @brief 将无单位的 SVG 用户坐标数值解析为基线偏移量。
     *
     * @param value 待解析的数值字符串。
     * @return 绝对值不超过 32768 的偏移量；非法或越界时返回 `nil`。
     */
    private static func svgShiftInUserUnits(_ value: String) -> CGFloat? {
        guard let points = Double(value), abs(points) <= 32_768 else { return nil }
        return CGFloat(points)
    }

    /**
     * @brief 计算并更新 SVG 文本元素及其子节点的行高、主导/对齐基线以及 `baseline-shift` 累计偏移。
     *
     * @param element 当前处理的章节元素。
     * @param declarations 元素的 CSS 声明字典。
     * @param inherited 父元素继承样式。
     * @param style 待原地更新基线状态的元素样式。
     * @param font 按样式解析主 `CTFont` 的回调。
     * @param height 查询指定基线在给定字体下高度偏移的回调（带缓存）。
     */
    private static func resolveSVGBaseline(for element: EBookChapter.Element, declarations: [String: String],
                                           inherited: Style, style: inout Style, font: (Style) -> EBookFont,
                                           height: (SVGBaseline, EBookFont) -> CGFloat) {
        func property(_ key: String) -> String? {
            (declarations[key] ?? element.attributes[key])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        if let lineHeight = property("line-height") {
            if ["normal", "initial", "revert", "revert-layer"].contains(lineHeight) {
                style.svgBaseline.lineHeight = .normal
            } else if let multiple = Double(lineHeight), multiple.isFinite, multiple >= 0 {
                style.svgBaseline.lineHeight = .multiple(min(CGFloat(multiple), 64))
            } else if let length = EBookCSSMeasurement(lineHeight, nonnegative: true) {
                style.svgBaseline.lineHeight = .points(length.resolve(relative: style.size, em: style.size))
            }
        }
        guard element.namespace == EBookMarkup.svgNamespace else { return }
        let authoredDominant = property("dominant-baseline")
        if let value = authoredDominant {
            if ["auto", "initial", "revert", "revert-layer"].contains(value) { style.svgBaseline.dominant = nil }
            else if let baseline = SVGBaseline(value) { style.svgBaseline.dominant = baseline }
        }
        let root = EBookMarkup.svgTextRoots.contains(element.name)
        guard root || inherited.svgBaseline.inText else { return }
        style.svgBaseline.inText = true
        let changesDominant = authoredDominant.map { SVGBaseline($0) != nil || ["initial", "revert", "revert-layer"].contains($0) } ?? false
        if root || changesDominant { style.svgBaseline.alignment = nil }
        if let value = property("alignment-baseline"), value != "inherit" {
            style.svgBaseline.alignment = value == "auto" ? nil : SVGBaseline(value)
        }
        let automatic: SVGBaseline = style.mode == .horizontal ? .alphabetic : .central
        let alignment = style.svgBaseline.alignment ?? style.svgBaseline.dominant ?? automatic
        let shift = property("baseline-shift")
        let own: CGFloat
        switch shift {
        case "inherit":
            own = inherited.svgBaseline.ownShift
        case "sub", "super":
            let superscript = shift == "super"
            let parent = font(inherited)
            let size = parent.size
            let fallback = superscript ? size / 3 : size / 5
            #if !EBOOK_HB_ONLY
            let offset = superscript ? 24 : 16
            if case .native(let parent) = parent, let data = CTFontCopyTable(parent, CTFontTableTag(kCTFontTableOS2), []), CFDataGetLength(data) > offset + 1,
               let bytes = CFDataGetBytePtr(data), CTFontGetUnitsPerEm(parent) > 0 {
                let units = Int16(bitPattern: UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]))
                let distance = CGFloat(units) * size / CGFloat(CTFontGetUnitsPerEm(parent))
                own = (superscript ? 1 : -1) * (distance > 0 ? distance : fallback)
            } else {
                own = superscript ? fallback : -fallback
            }
            #else
            own = superscript ? fallback : -fallback
            #endif
        default:
            if let shift, let points = svgShiftInUserUnits(shift) {
                own = points
            } else if let shift, let amount = EBookCSSMeasurement(shift) {
                let current = font(style)
                own = amount.resolve(relative: style.svgBaseline.lineHeight.points(in: current), em: current.size)
            } else { own = 0 }
        }
        style.svgBaseline.ownShift = own
        style.svgBaseline.shift = inherited.svgBaseline.shift + own
        let baselineHeight = alignment == automatic ? 0 : height(alignment, font(style)) - height(automatic, font(style))
        // A positive CSS shift moves the glyph toward the over edge of the line.
        style.svgBaseline.offset = baselineHeight - style.svgBaseline.shift
    }

    /**
     * @brief 根据元素标签语义（如标题、加粗、斜体、等宽、`dir` 属性与超链接）从父样式派生用户代理默认样式。
     *
     * @param element 目标章节元素。
     * @param inherited 父元素继承样式。
     * @return 应用标签默认样式后的 `Style`。
     */
    private static func defaultStyle(for element: EBookChapter.Element, inherited: Style) -> Style {
        var style = inherited
        if element.link != nil {
            style.link = true
            style.underline = true
        }
        style.language = element.language ?? inherited.language
        switch element.attributes["dir"]?.lowercased() {
        case "rtl": style.direction = .rightToLeft
        case "ltr": style.direction = .leftToRight
        case "auto": style.direction = .natural
        default: break
        }
        switch element.name {
        case "b", "strong", "th": style.bold = true
        case "em", "i", "cite", "dfn", "var": style.italic = true
        case "u", "ins": style.underline = true
        case "code", "kbd", "samp", "pre": style.monospace = true
        case "small": style.size *= 0.85
        case "h1", "h2", "h3", "h4", "h5", "h6":
            style.bold = true
            let rank = Int(element.name.suffix(1)) ?? 6
            style.size *= [1.9, 1.55, 1.3, 1.15, 1.0, 0.93][rank - 1]
        default: break
        }
        return style
    }

    /**
     * @brief 将常规 CSS 排版声明（字体、字号、字重、行高、对齐、缩进、书写模式与纵中横等）应用到元素样式上。
     *
     * @param declarations CSS 声明字典。
     * @param style 待原地更新的元素样式。
     * @param inherited 父元素继承样式（用于计算相对 `em` 字号）。
     * @param baseSize 根字号（`rem` 基准点值）。
     */
    private static func apply(_ declarations: [String: String], to style: inout Style, inherited: Style, baseSize: CGFloat) {
        if let family = declarations["font-family"] {
            style.fontFamilies = EBookCSS.families(family)
            style.monospace = false
        }
        if let size = declarations["font-size"], let points = length(size, em: inherited.size, rem: baseSize) {
            style.size = min(max(points, 5), 144)
        }
        if let weight = declarations["font-weight"] {
            switch weight.lowercased() {
            case "bold", "bolder": style.bold = true
            case "normal", "lighter": style.bold = false
            default: if let weight = Int(weight) { style.bold = weight >= 600 }
            }
        }
        switch declarations["font-style"]?.lowercased() {
        case "italic", "oblique": style.italic = true
        case "normal": style.italic = false
        default: break
        }
        switch declarations["font-kerning"]?.lowercased() {
        case "none": style.disablesFontKerning = true
        case "auto", "normal", "initial": style.disablesFontKerning = false
        default: break
        }
        if let value = declarations["font-variant-ligatures"],
           let features = EBookCSS.fontFeatures(value, property: "font-variant-ligatures") {
            style.ligatureFeatures = features
        }
        if let value = declarations["font-feature-settings"],
           let features = EBookCSS.fontFeatures(value, property: "font-feature-settings") {
            style.fontFeatures = features
        }
        if let decoration = declarations["text-decoration-line"] ?? declarations["text-decoration"] {
            style.underline = EBookCSS.words(in: decoration.lowercased()[...]).contains("underline")
        }
        if let height = declarations["line-height"] {
            if height == "normal" { style.lineHeight = nil }
            else if let multiple = Double(height), multiple.isFinite, multiple > 0 { style.lineHeight = min(multiple * style.size, 432) }
            else if let points = length(height, em: style.size, rem: baseSize), points > 0 { style.lineHeight = min(points, 432) }
        }
        switch declarations["direction"]?.lowercased() {
        case "rtl": style.direction = .rightToLeft
        case "ltr": style.direction = .leftToRight
        default: break
        }
        if let indent = declarations["text-indent"]?.lowercased() {
            if ["initial", "revert", "revert-layer"].contains(indent) { style.firstLineIndent = 0 }
            else if !indent.contains("%"), let length = EBookCSSMeasurement(indent) {
                style.firstLineIndent = length.resolve(relative: 0, em: style.size, rem: baseSize)
            }
        }
        switch declarations["text-align"]?.lowercased() {
        case "center": style.alignment = .center
        case "justify": style.alignment = .justified
        case "left": style.alignment = .left
        case "right": style.alignment = .right
        case "start": style.alignment = .natural
        case "end": style.alignment = style.direction == .rightToLeft ? .left : .right
        default: break
        }
        style.mode = EBookWritingMode.authored(EBookWritingMode.cssValue(in: declarations)) ?? style.mode
        if let combine = declarations["text-combine-upright"] ?? declarations["-epub-text-combine"] ?? declarations["-webkit-text-combine"] {
            if ["none", "initial"].contains(combine.lowercased()) { style.combination = nil }
            else if let value = Combination(combine) { style.combination = value }
        }
    }

    /**
     * @brief 解析字体/行高类 CSS 长度值（支持 `rem`、`em`、`px`、`pt`、`%` 及 `"0"`）。
     *
     * @param value CSS 长度字符串。
     * @param em 当前上下文的 `em` 点值。
     * @param rem 文档根元素的 `rem` 点值。
     * @return 换算后的点值；格式无效时返回 `nil`。
     */
    private static func length(_ value: String, em: CGFloat, rem: CGFloat) -> CGFloat? {
        for (suffix, scale) in [("rem", rem), ("em", em), ("px", 1), ("pt", 4.0 / 3), ("%", em / 100)] where value.hasSuffix(suffix) {
            guard let number = Double(value.dropLast(suffix.count)), number.isFinite else { return nil }
            return number * scale
        }
        return value == "0" ? 0 : nil
    }

    /**
     * @brief 解析不允许使用百分比的间距类长度（用于 `letter-spacing`、`word-spacing` 与列表内边距）。
     *
     * @param value CSS 长度字符串。
     * @param em 当前元素的 `em` 点值。
     * @param rem 文档根元素的 `rem` 点值。
     * @return 换算后的点值；含百分号或语法无效时返回 `nil`。
     */
    private static func spacingLength(_ value: String, em: CGFloat, rem: CGFloat) -> CGFloat? {
        guard !value.contains("%") else { return nil }
        if let points = length(value, em: em, rem: rem) { return points }
        return EBookCSSMeasurement(value)?.resolve(relative: 0, em: em, rem: rem)
    }

    /**
     * @brief 结合阅读外观设置查找或创建元素样式对应的 `FontFamily` 并写入缓存。
     *
     * @param style 元素计算样式。
     * @param appearance 当前阅读外观配置。
     * @param fonts 字体键到 `FontFamily` 的缓存字典。
     * @param embedded 嵌入字体加载器。
     * @return 对应的 `FontFamily` 实例。
     */
    private static func styledFont(for style: Style, appearance: LayoutAppearance,
                                   fonts: inout [FontKey: ResolvedFamily], embedded: inout EmbeddedFonts) -> ResolvedFamily {
        let scale = CGFloat(min(max(appearance.textSize, LayoutAppearance.textSizes.lowerBound), LayoutAppearance.textSizes.upperBound)) / 100
        let size = style.size * scale
        let families: [String]
        if style.monospace { families = ["monospace"] }
        else {
            switch appearance.font {
            case .publication: families = style.fontFamilies
            case .serif: families = ["serif"]
            case .sansSerif: families = ["sans-serif"]
            }
        }
        let key = FontKey(size: size, families: families, bold: style.bold, italic: style.italic,
                          useEmbeddedFonts: appearance.font == .publication && !style.monospace,
                          features: style.ligatureFeatures.merging(style.fontFeatures) { _, lowLevel in lowLevel })
        if let cached = fonts[key] { return cached }
        let font: ResolvedFamily
        #if !EBOOK_HB_ONLY
        if appearance.textBackend == .harfBuzz {
            font = ResolvedFamily(primary: .hb(embedded.hbFont(key)), cascade: nil)
        } else {
            let cascade = makeFont(key, embedded: &embedded)
            font = ResolvedFamily(primary: .native(cascade.primary), cascade: cascade)
        }
        #else
        font = ResolvedFamily(primary: .hb(embedded.hbFont(key)))
        #endif
        fonts[key] = font
        return font
    }

    /**
     * @brief 将计算后的 `Style` 转换为 Core Text 及自定义排版扩展属性字典。
     *
     * @param style 元素计算样式。
     * @param mode 当前文本运行生效的书写模式。
     * @param appearance 当前阅读外观配置。
     * @param paragraph 已缓存的段落样式对象。
     * @param fonts 字体族缓存字典。
     * @param embedded 嵌入字体加载器。
     * @return 可直接施加于 `NSMutableAttributedString` 的属性字典。
     */
    private static func attributes(for style: Style, mode: EBookWritingMode, appearance: LayoutAppearance,
                                   paragraph: AnyObject, fonts: inout [FontKey: ResolvedFamily],
                                   embedded: inout EmbeddedFonts) -> [NSAttributedString.Key: Any] {
        let scale = CGFloat(min(max(appearance.textSize, LayoutAppearance.textSizes.lowerBound), LayoutAppearance.textSizes.upperBound)) / 100
        let family = styledFont(for: style, appearance: appearance, fonts: &fonts, embedded: &embedded)
        let font = family.primary
        let size = font.size
        let spacing: CGFloat? = switch appearance.letterSpacing {
        case .publication: style.letterSpacing.map { min(max($0 * scale, -size / 4), size) }
        case .tight: -size * 0.025
        case .regular: 0
        case .wide: size * 0.055
        }
        let fillsWithSVG = EBookFixedPage.isSVGPaintReference(style.svgFill)
        let color: String? = switch style.svgFill {
        case let fill? where EBookCSSColor.isCurrent(fill): style.color ?? "black"
        case "none": "transparent"
        case _ where fillsWithSVG: "transparent"
        case let fill?: fill
        case nil: style.color
        }
        let textColor = EBookCSSColor.resolve(color)
            ?? (style.link ? linkColor(appearance.theme) : foreground(appearance.theme))
        let fill = style.svgFillOpacity == 1 ? textColor
            : textColor.copy(alpha: textColor.alpha * style.svgFillOpacity) ?? textColor
        var attributes: [NSAttributedString.Key: Any] = [

            .init(TextAttribute.foregroundColor as String): fill,
            .init(TextAttribute.verticalForms as String): mode != .horizontal,
            (paragraph is EBookHBParagraph ? .ebookHBParagraph : .init(TextAttribute.paragraphStyle as String)): paragraph,
            .init(TextAttribute.underlineStyle as String): style.underline ? 1 : 0
        ]
        font.apply(to: &attributes)
        #if !EBOOK_HB_ONLY
        attributes[fontFamily] = family.cascade
        #endif
        if style.suppressesKerning(in: mode) {
            // A zero kern suppresses font pairs while tracking still supplies authored spacing.
            attributes[kernAttribute] = 0
            if let spacing { attributes[trackingAttribute] = spacing }
        } else if let spacing {
            attributes[kernAttribute] = spacing
        }
        if let language = style.language { attributes[.init(TextAttribute.language as String)] = language }
        if style.svgFill != nil {
            var painting: [String: String] = [:]
            if let stroke = style.svgStroke["stroke"], stroke != "none" {
                painting = style.svgStroke
            }
            if fillsWithSVG {
                painting["fill"] = style.svgFill
                painting["fill-opacity"] = String(Double(style.svgFillOpacity))
            }
            if !painting.isEmpty { painting["color"] = style.color }
            // A plain tspan must clear the paint installed by its parent.
            attributes[svgPaint] = painting as NSDictionary
        }
        if style.svgBaseline.inText {
            let painted = style.svgFill != "none" || style.svgStroke["stroke"].map { $0 != "none" } == true
            attributes[svgPointerDisabled] = !style.svgPointerEvents.admits(visible: style.svgVisible, painted: painted)
            attributes[svgHidden] = !style.svgVisible
            attributes[svgBaselineOffset] = style.svgBaseline.offset
            attributes[svgLineHeight] = style.svgBaseline.lineHeight.points(in: font)
            attributes[svgWhitespace] = style.svgWhitespace.rawValue
            attributes[svgWrapPolicy] = style.svgWrapPolicy.rawValue
            attributes[localWritingMode] = mode.rawValue
            attributes[svgOrientation] = mode == .horizontal ? "horizontal" : style.svgOrientation.rawValue
        }
        return attributes
    }

    /**
     * @brief 根据 `FontKey` 按声明顺序解析嵌入字体与系统字体，并组装带级联表的 `FontFamily`。
     *
     * @param key 字体查找键。
     * @param embedded 嵌入字体加载器。
     * @return 包含主字体、候选字面链与可选系统兜底字体的 `FontFamily`。
     */
    #if !EBOOK_HB_ONLY
    private static func makeFont(_ key: FontKey, embedded: inout EmbeddedFonts) -> FontFamily {
        var choices: [FontChoice] = []
        for family in key.families {
            if key.useEmbeddedFonts, let authored = embedded.fonts(for: family, key: key) {
                choices.append(contentsOf: authored)
            } else if let font = installedFont(for: family, key: key) {
                choices.append(FontChoice(font))
            }
        }
        func systemFont() -> CTFont {
            installedFont(for: "serif", key: key) ?? CTFontCreateWithName("Georgia" as CFString, key.size, nil)
        }
        guard !choices.isEmpty else { return FontFamily(primary: systemFont()) }
        // Use the space face for line metrics. The cluster pass retains the full authored order.
        let metricsIndex = choices.firstIndex(where: \.providesSpaceMetrics) ?? 0
        let metrics = choices[metricsIndex]
        if metrics.embedded, isEmbeddedSerif(metrics.font), let serif = installedFont(for: "TimesNewRomanPSMT", key: key) {
            choices.append(FontChoice(serif, restricting: phoneticLetters))
        }
        // Enforce subset coverage in the cluster pass before Core Text can choose a system substitute.
        let cascade = choices.enumerated().compactMap { index, face in
            index == metricsIndex || face.restricted ? nil : CTFontCopyFontDescriptor(face.font)
        }
        let font: CTFont
        if cascade.isEmpty {
            font = metrics.font
        } else {
            let descriptor = CTFontDescriptorCreateWithAttributes(
                [kCTFontCascadeListAttribute as String: cascade] as CFDictionary)
            font = CTFontCreateCopyWithAttributes(metrics.font, 0, nil, descriptor)
        }
        return FontFamily(primary: font, primaryFace: metrics.font, choices: choices, systemFallback: metrics.restricted ? systemFont() : nil)
    }

    /**
     * @brief 对属性字符串按字簇（grapheme cluster）执行 `unicode-range` 与多字面顺序回退替换。
     *
     * 确保组合重音或 Emoji 序列作为一个整体选中同一候选字面，并把相邻同字体替换合并以减少属性变更次数。
     *
     * @param text 待原地应用字体回退的可变属性字符串。
     */
    private static func applyFontFallbacks(to text: NSMutableAttributedString) {
        let fontKey = NSAttributedString.Key(TextAttribute.font as String)
        let source = text.string as NSString
        var changes: [(NSRange, CTFont)] = []
        text.enumerateAttribute(fontFamily, in: NSRange(location: 0, length: source.length)) { value, range, stop in
            guard !Task.isCancelled else {
                stop.pointee = true
                return
            }
            guard let family = value as? FontFamily, family.choices.count > 1 || family.systemFallback != nil else { return }
            // Ruby and other inline runs can change size within one font family.
            // Attribute ranges remain valid until the deferred replacements below.
            var fontRange = NSRange(location: 0, length: 0)
            var currentFont: CTFont?
            // A subset earlier in the cascade can override the face used for space metrics.
            let first = family.choices.first
            let primaryCoverage = first?.font === family.primaryFace ? first?.coverage : nil
            var offset = range.location
            while offset < NSMaxRange(range) {
                if offset.isMultiple(of: 256), Task.isCancelled {
                    stop.pointee = true
                    break
                }
                // The previous full cluster established this boundary. Look beyond the font
                // range as a combining mark or variation selector may start the next run.
                if let primaryCoverage, currentFont === family.primary, offset < NSMaxRange(fontRange) {
                    let unit = source.character(at: offset)
                    if (0x20...0x7e).contains(unit), offset + 1 < source.length,
                       source.character(at: offset + 1) < 0x80,
                       primaryCoverage.contains(Unicode.Scalar(UInt8(unit))) {
                        offset += 1
                        continue
                    }
                }
                let cluster = source.rangeOfComposedCharacterSequence(at: offset)
                offset = NSMaxRange(cluster)
                guard cluster.location >= range.location, offset <= NSMaxRange(range) else { continue }
                let choice: FontChoice?
                if cluster.length == 1, let scalar = Unicode.Scalar(source.character(at: cluster.location)) {
                    choice = family.choices.first { $0.coverage.contains(scalar) }
                } else {
                    // A decomposed accent or emoji sequence must use one face for the whole cluster.
                    let characters = source.substring(with: cluster)
                    let original = characters.unicodeScalars
                    let composed = characters.precomposedStringWithCanonicalMapping.unicodeScalars
                    choice = family.choices.first {
                        original.allSatisfy($0.coverage.contains) || composed.allSatisfy($0.coverage.contains)
                    }
                }
                guard let selected = choice?.font ?? family.systemFallback else { continue }
                if cluster.location >= NSMaxRange(fontRange) {
                    currentFont = text.attribute(fontKey, at: cluster.location, effectiveRange: &fontRange).map { $0 as! CTFont }
                }
                guard let current = currentFont else { continue }
                let font = selected === family.primaryFace || selected == family.primaryFace ? family.primary : selected
                if font === current { continue }
                let size = CTFontGetSize(current)
                let sized = CTFontGetSize(font) == size ? font : CTFontCreateCopyWithAttributes(font, size, nil, nil)
                guard sized != current else { continue }
                // Keep cluster selection intact, but apply adjacent replacements in one edit.
                if let last = changes.last, NSMaxRange(last.0) == cluster.location, last.1 === sized {
                    changes[changes.count - 1].0.length += cluster.length
                } else {
                    changes.append((cluster, sized))
                }
            }
        }
        for (range, font) in changes { text.addAttribute(fontKey, value: font, range: range) }
    }

    /**
     * @brief 解析系统已安装字体（含 `serif`/`sans-serif`/`monospace` 通用族映射），并应用粗斜体与 OpenType 特性。
     *
     * @param family CSS 字体族名称。
     * @param key 包含字号、粗斜体与 OpenType 特性的字体键。
     * @return 匹配到的系统 `CTFont`；系统未安装该字体时返回 `nil`。
     */
    private static func installedFont(for family: String, key: FontKey) -> CTFont? {
        let name: String
        switch family.lowercased() {
        case "serif": name = "Georgia"
        case "sans-serif", "system-ui": name = "Helvetica Neue"
        case "monospace": name = "Menlo"
        default: name = family
        }
        var font = CTFontCreateWithName(name as CFString, key.size, nil)
        guard [CTFontCopyPostScriptName(font), CTFontCopyFamilyName(font), CTFontCopyFullName(font)].contains(where: {
            ($0 as String).caseInsensitiveCompare(name) == .orderedSame
        }) else { return nil }
        var traits: CTFontSymbolicTraits = []
        if key.bold { traits.insert(.boldTrait) }
        if key.italic { traits.insert(.italicTrait) }
        if !traits.isEmpty {
            font = CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) ?? font
        }
        return settingFeatures(key.features, on: font)
    }

    /// @brief 国际音标扩展区（IPA Extensions 与 Phonetic Extensions）字符集，用于为嵌入衬线字体补充音标回退。
    private static let phoneticLetters = CharacterSet(charactersIn: "\u{0250}"..."\u{02af}")
        .union(CharacterSet(charactersIn: "\u{1d00}"..."\u{1dbf}"))

    /**
     * @brief 读取字体 OS/2 表中的 `sFamilyClass` 与 PANOSE 字段判断嵌入字体是否属于衬线体。
     *
     * @param font 待检测的嵌入字体对象。
     * @return 判定为衬线体时返回 `true`。
     */
    private static func isEmbeddedSerif(_ font: CTFont) -> Bool {
        guard let data = CTFontCopyTable(font, CTFontTableTag(kCTFontTableOS2), []),
              CFDataGetLength(data) >= 34, let bytes = CFDataGetBytePtr(data) else { return false }
        // The OS/2 table can identify a serif face through its family class or PANOSE Latin Text serif style.
        let familyClass = bytes[30]
        return (1...5).contains(familyClass) || familyClass == 7
            || (familyClass == 0 && bytes[32] == 2 && (2...10).contains(bytes[33]))
    }

    /**
     * @brief 将指定的 OpenType 特性标签与取值字典写入字体描述符并生成派生 `CTFont`。
     *
     * @param features OpenType 4 字符特性标签到整型开关值的映射。
     * @param font 源字体对象。
     * @return 应用特性后的新 `CTFont`；`features` 为空时直接返回原字体。
     */
    private static func settingFeatures(_ features: [String: Int], on font: CTFont) -> CTFont {
        guard !features.isEmpty else { return font }
        let settings: [[String: Any]] = features.sorted { $0.key < $1.key }.map { tag, value in
            [kCTFontOpenTypeFeatureTag as String: tag, kCTFontOpenTypeFeatureValue as String: value]
        }
        let descriptor = CTFontDescriptorCreateWithAttributes(
            [kCTFontFeatureSettingsAttribute as String: settings] as CFDictionary)
        return CTFontCreateCopyWithAttributes(font, 0, nil, descriptor)
    }
    #endif

    // Appearance is constant for one typography pass.
    /**
     * @brief 段落样式缓存键，唯一标识单次排版中影响 `CTParagraphStyle` 的全部段落属性。
     */
    private struct ParagraphKey: Hashable {
        /// @brief 段落文本对齐方式。
        let alignment: ParagraphAlignment
        /// @brief 段落基础书写方向。
        let direction: ParagraphDirection
        /// @brief 段落基准字号（未叠加外观缩放）。
        let size: CGFloat
        /// @brief 出版商声明的行高点值。
        let lineHeight: CGFloat?
        /// @brief 列表悬挂缩进基准量。
        let listInset: CGFloat
        /// @brief 首行缩进基准量。
        let firstLineIndent: CGFloat
        let listMarkerWidth: CGFloat?
        let boxLeft: CGFloat
        let boxRight: CGFloat
        let marginBefore: CGFloat?
        let marginAfter: CGFloat?
    }

    /**
     * @brief 根据段落样式键与阅读外观设置构造 Core Text `CTParagraphStyle`。
     *
     * @param style 段落样式键。
     * @param appearance 当前阅读外观配置（提供字号缩放与行距策略）。
     * @return 构建完成的 `CTParagraphStyle` 对象。
     */
    private static func paragraph(_ style: ParagraphKey, appearance: LayoutAppearance) -> AnyObject {
        let textScale = CGFloat(min(max(appearance.textSize, LayoutAppearance.textSizes.lowerBound), LayoutAppearance.textSizes.upperBound)) / 100
        var alignment = style.alignment
        var direction = style.direction
        let rtl = direction == .rightToLeft
        let head = (style.listInset + (rtl ? style.boxRight : style.boxLeft)) * textScale
        let indent = head + (style.listMarkerWidth.map { -$0 } ?? style.firstLineIndent) * textScale
        func hbParagraph() -> EBookHBParagraph {
            var result = HBParagraphStyle()
            result.alignment = switch alignment {
            case .center: .center
            case .left: .start
            case .right: .end
            case .justified: .justified
            default: .natural
            }
            result.direction = direction == .rightToLeft ? .rightToLeft : direction == .leftToRight ? .leftToRight : .natural
            result.headIndent = max(0, head)
            result.firstLineHeadIndent = max(0, indent)
            result.tailIndent = max(0, (rtl ? style.boxLeft : style.boxRight) * textScale)
            result.spacingBefore = max(0, (style.marginBefore ?? 0) * textScale)
            result.spacingAfter = max(0, (style.marginAfter ?? (style.listMarkerWidth == nil ? 6 : 0)) * textScale)
            result.lineSpacing = max(0, appearance.lineSpacing.additionalLeading(at: style.size,
                publicationLineHeight: style.lineHeight) * textScale)
            if style.listMarkerWidth != nil, head > 0 { result.tabStops = [head] }
            return EBookHBParagraph(result)
        }
        #if !EBOOK_HB_ONLY
        if appearance.textBackend == .harfBuzz { return hbParagraph() }
        let lengths: [(CTParagraphStyleSpecifier, CGFloat)] = [
            (.headIndent, head), (.firstLineHeadIndent, indent),
            (.tailIndent, -(rtl ? style.boxLeft : style.boxRight) * textScale),
            (.paragraphSpacingBefore, (style.marginBefore ?? 0) * textScale),
            (.paragraphSpacing, (style.marginAfter ?? (style.listMarkerWidth == nil ? 6 : 0)) * textScale),
            (.lineSpacingAdjustment, appearance.lineSpacing.additionalLeading(at: style.size, publicationLineHeight: style.lineHeight) * textScale)
        ]
        let values = lengths.map(\.1)
        return values.withUnsafeBufferPointer { values in
            withUnsafePointer(to: &alignment) { alignment in
                withUnsafePointer(to: &direction) { direction in
                    var settings = [
                        CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<ParagraphAlignment>.size, value: alignment),
                        CTParagraphStyleSetting(spec: .baseWritingDirection, valueSize: MemoryLayout<ParagraphDirection>.size, value: direction)
                    ]
                    for (index, length) in lengths.enumerated() {
                        settings.append(CTParagraphStyleSetting(spec: length.0, valueSize: MemoryLayout<CGFloat>.size,
                                                                value: values.baseAddress! + index))
                    }
                    guard style.listMarkerWidth != nil else { return CTParagraphStyleCreate(settings, settings.count) }
                    let tabs = [CTTextTabCreate(.left, head, [:] as CFDictionary)] as CFArray
                    return withUnsafePointer(to: tabs) { tabStops in
                        settings.append(CTParagraphStyleSetting(spec: .tabStops,
                                                                valueSize: MemoryLayout<CFArray>.size, value: tabStops))
                        return CTParagraphStyleCreate(settings, settings.count)
                    }
                }
            }
        }
        #else
        return hbParagraph()
        #endif
    }

    /**
     * @brief 返回指定阅读主题对应的纸张背景色。
     *
     * @param theme 阅读外观主题。
     * @return 对应的 `CGColor` 背景色。
     */
    public static func background(_ theme: LayoutAppearance.Theme) -> CGColor {
        switch theme {
        case .light: CGColor(gray: 1, alpha: 1)
        case .paper: CGColor(red: 0.98, green: 0.94, blue: 0.85, alpha: 1)
        case .dark: CGColor(red: 0.10, green: 0.10, blue: 0.12, alpha: 1)
        }
    }

    /**
     * @brief 返回指定阅读主题对应的默认正文前景色。
     *
     * @param theme 阅读外观主题。
     * @return 对应的 `CGColor` 前景色。
     */
    public static func foreground(_ theme: LayoutAppearance.Theme) -> CGColor {
        CGColor(gray: theme == .dark ? 0.93 : 0.10, alpha: 1)
    }

    /**
     * @brief 返回指定阅读主题对应的默认超链接文本颜色。
     *
     * @param theme 阅读外观主题。
     * @return 对应的 `CGColor` 链接颜色。
     */
    private static func linkColor(_ theme: LayoutAppearance.Theme) -> CGColor {
        theme == .dark ? CGColor(red: 0.55, green: 0.76, blue: 1, alpha: 1) : CGColor(red: 0.05, green: 0.30, blue: 0.68, alpha: 1)
    }
}
