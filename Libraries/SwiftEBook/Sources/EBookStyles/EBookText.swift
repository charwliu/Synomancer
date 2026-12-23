/**
 * @file EBookText.swift
 * @brief 定义章节逻辑文本、段落索引、DOM 源码双向定位映射及空白折叠文本构建器。
 */

import PublicationCore
import Foundation

/**
 * @brief 描述位置处于边界处时归属于前一侧还是后一侧的亲和方向。
 */
public enum TextAffinity: Equatable, Sendable {
    /// @brief 偏向边界之前的内容（对应 EPUB CFI `;s=b`）。
    case before
    /// @brief 偏向边界之后的内容（对应 EPUB CFI `;s=a`）。
    case after
}

/**
 * @brief 章节提取后的不可变逻辑文本及其与原始 DOM 节点之间的双向映射索引。
 *
 * 所有逻辑偏移均以 UTF-16 代码单元计量，与 Core Text、NSString 及 EPUB CFI 字符偏移保持一致。
 */
public struct EBookText: Sendable {
    /**
     * @brief 描述原始 DOM 文本节点内的一段 UTF-16 源码切片。
     */
    public struct Source: Sendable {
        /// @brief 原始文本节点在文档树中的 CFI 路径索引序列。
        public let path: [Int]
        /// @brief 该切片在对应文本节点内的 UTF-16 字符范围。
        public var range: Range<Int>
    }

    /**
     * @brief 将一段逻辑文本范围映射到一个或多个原始 DOM 源码切片的跨度记录。
     */
    public struct Span: Sendable {
        /// @brief 在 `EBookText.string` 中的 UTF-16 逻辑范围。
        public var logical: Range<Int>
        /// @brief 与该逻辑范围对应的原始 DOM 源码切片列表。
        public var sources: [Source]
        /// @brief 指示逻辑偏移与单一源码切片偏移是否一一线性对应。
        public let linear: Bool
        /// @brief 指示该跨度是否为不可拆分的原子替代元素（如图片、公式占位）。
        public var atomic = false
    }

    /**
     * @brief 记录原始文档中一段可折叠空白的位置，包括在文本提取阶段被丢弃的空白段。
     */
    public struct InlineWhitespace: Sendable {
        /// @brief 该空白段在逻辑文本中所对应的 UTF-16 偏移。
        public let offset: Int
        /// @brief 该空白段所在原始 DOM 文本节点的 CFI 路径。
        public let path: [Int]
    }

    /// @brief 提取并规范化空白后的完整章节逻辑字符串。
    public let string: String
    /// @brief `string` 的 UTF-16 代码单元总长度。
    public let length: Int
    /// @brief 按升序排列且互不重叠的段落 UTF-16 范围列表。
    public let paragraphs: [Range<Int>]
    /// @brief 段落之间自动插入的块级换行分隔符在 `string` 中的 UTF-16 偏移集合。
    public let paragraphSeparators: Set<Int>
    /// @brief 由连续空白折叠生成的单空格在 `string` 中的 UTF-16 偏移集合（仅追踪行内空白时填充）。
    public let collapsedSpaces: Set<Int>
    /// @brief 按逻辑偏移升序排列的原始可折叠空白记录列表。
    private let inlineWhitespace: [InlineWhitespace]
    /// @brief 按逻辑范围有序排列的逻辑-源码映射跨度表。
    private let spans: [Span]
    /// @brief 按 DOM 节点路径分组的 `spans` 下标倒排索引，用于加速源码到逻辑偏移查询。
    private let byPath: [[Int]: [Int]]

    /**
     * @brief 查找位于指定逻辑偏移区间及前后盒路径之间的原始行内空白偏移。
     *
     * 当多个空白段被折叠到同一逻辑偏移时，利用 DOM CFI 路径的字典序区分哪一段空白属于当前独立行内流间隙。
     *
     * @param offsets 待检索的逻辑 UTF-16 偏移闭区间。
     * @param previous 前一个行内盒的 DOM 路径；无前驱时为 `nil`。
     * @param next 后一个行内盒的 DOM 路径；无后继时为 `nil`。
     * @return 匹配到的行内空白逻辑偏移；无匹配项时返回 `nil`。
     */
    public func whitespace(at offsets: ClosedRange<Int>, afterBox previous: [Int]?, beforeBox next: [Int]?) -> Int? {
        // The source may have collapsed several runs at one logical offset. A CFI path identifies
        // which of those runs belongs to this gap in the independently laid out inline flow.
        var lower = 0
        var upper = inlineWhitespace.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if inlineWhitespace[middle].offset < offsets.lowerBound { lower = middle + 1 }
            else { upper = middle }
        }
        for run in inlineWhitespace[lower...] {
            if run.offset > offsets.upperBound { break }
            if let previous, !previous.lexicographicallyPrecedes(run.path) || run.path.starts(with: previous) { continue }
            if let next, !run.path.lexicographicallyPrecedes(next) { continue }
            return run.offset
        }
        return nil
    }

    /**
     * @brief 提取所有非原子且源自单一连续 DOM 路径的纯文本运行区间，并合并相邻同路径项。
     *
     * @return `(path, range)` 元组数组，表示各连续纯文本片段对应的 DOM 路径与逻辑 UTF-16 范围。
     */
    public func plainTextRuns() -> [(path: [Int], range: Range<Int>)] {
        var runs: [(path: [Int], range: Range<Int>)] = []
        for span in spans where !span.atomic {
            guard let path = span.sources.first?.path, span.sources.allSatisfy({ $0.path == path }) else { continue }
            if let last = runs.indices.last, runs[last].path == path, runs[last].range.upperBound == span.logical.lowerBound {
                runs[last].range = runs[last].range.lowerBound..<span.logical.upperBound
            } else {
                runs.append((path, span.logical))
            }
        }
        return runs
    }

    /**
     * @brief 使用构建器汇总的数据初始化 `EBookText` 并建立按 DOM 路径检索的倒排索引。
     *
     * @param string 完整逻辑文本字符串。
     * @param length 逻辑文本 UTF-16 长度。
     * @param paragraphs 有序不重叠的段落范围数组。
     * @param paragraphSeparators 段落分隔符偏移集合。
     * @param collapsedSpaces 折叠空格偏移集合。
     * @param inlineWhitespace 行内可折叠空白记录数组。
     * @param spans 逻辑与源码映射跨度数组。
     */
    fileprivate init(string: String, length: Int, paragraphs: [Range<Int>], paragraphSeparators: Set<Int>,
                     collapsedSpaces: Set<Int>, inlineWhitespace: [InlineWhitespace], spans: [Span]) {
        self.string = string
        self.length = length
        self.paragraphs = paragraphs
        self.paragraphSeparators = paragraphSeparators
        self.collapsedSpaces = collapsedSpaces
        self.inlineWhitespace = inlineWhitespace
        self.spans = spans
        var index: [[Int]: [Int]] = [:]
        for (position, span) in spans.enumerated() {
            for source in span.sources where index[source.path]?.last != position {
                index[source.path, default: []].append(position)
            }
        }
        self.byPath = index
    }

    /**
     * @brief 判断指定的 UTF-16 偏移是否位于合法的 Unicode 标量边界（不落在 UTF-16 代理对中间）。
     *
     * @param offset 待检测的 UTF-16 逻辑偏移。
     * @return 若偏移在 `0...length` 内且不指向低代理码元则返回 `true`。
     */
    public func isScalarBoundary(_ offset: Int) -> Bool {
        guard (0...length).contains(offset) else { return false }
        return offset == length || !(0xdc00...0xdfff).contains((string as NSString).character(at: offset))
    }

    // Paragraphs are ordered and disjoint. Skip the chapter prefix without
    // copying it, including when the offset falls between two paragraphs.
    /**
     * @brief 通过二分查找返回所有结束位置严格大于指定偏移的段落切片。
     *
     * 段落列表有序且互不重叠，该方法可在不复制前缀的情况下跳过之前的章节段落。
     *
     * @param offset 参考 UTF-16 逻辑偏移。
     * @return 从首个满足 `upperBound > offset` 的段落开始的 `ArraySlice`。
     */
    public func paragraphs(endingAfter offset: Int) -> ArraySlice<Range<Int>> {
        var lower = 0
        var upper = paragraphs.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if paragraphs[middle].upperBound <= offset { lower = middle + 1 }
            else { upper = middle }
        }
        return paragraphs[lower...]
    }

    /**
     * @brief 查找包含指定 UTF-16 逻辑偏移的段落范围。
     *
     * @param offset 目标 UTF-16 逻辑偏移。
     * @return 包含该偏移的段落范围；若偏移落在段落分隔符或越界处则返回 `nil`。
     */
    public func paragraph(containing offset: Int) -> Range<Int>? {
        guard let first = paragraphs(endingAfter: offset).first, first.contains(offset) else { return nil }
        return first
    }

    /**
     * @brief 返回与指定 UTF-16 范围相交的所有段落区间，并将每个段落钳制到查询范围内。
     *
     * @param range 查询的逻辑 UTF-16 范围。
     * @return 与 `range` 相交且经过边界钳制的段落范围数组。
     */
    public func paragraphs(in range: Range<Int>) -> [Range<Int>] {
        paragraphs(endingAfter: range.lowerBound)
            .prefix(while: { $0.lowerBound < range.upperBound })
            .map { $0.clamped(to: range) }
    }

    /**
     * @brief 将逻辑文本中的 UTF-16 偏移映射回原始 DOM 源码定位点。
     *
     * @param offset 逻辑文本中的 UTF-16 偏移。
     * @param affinity 当偏移落在两个跨度交界处时采用的归属方向。
     * @return 对应的 `EBookPoint`；若偏移越界或文本无源码跨度则返回 `nil`。
     */
    public func sourcePoint(at offset: Int, affinity: TextAffinity) -> EBookPoint? {
        guard (0...length).contains(offset), !spans.isEmpty else { return nil }
        var lower = 0
        var upper = spans.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let boundary = spans[middle].logical.upperBound
            if boundary < offset || (boundary == offset && affinity == .after) { lower = middle + 1 }
            else { upper = middle }
        }
        var index = min(lower, spans.count - 1)
        if affinity == .before, index > 0, offset <= spans[index].logical.lowerBound { index -= 1 }
        let span = spans[index]
        let delta = min(max(0, offset - span.logical.lowerBound), span.logical.count)
        if span.linear, let source = span.sources.first {
            return EBookPoint(path: source.path, offset: source.range.lowerBound + delta)
        }
        if delta == 0, let source = span.sources.first {
            return EBookPoint(path: source.path, offset: source.range.lowerBound)
        }
        return span.sources.last.map { EBookPoint(path: $0.path, offset: $0.range.upperBound) }
    }

    /**
     * @brief 将原始 DOM 源码定位点映射回逻辑文本中的 UTF-16 偏移。
     *
     * 当同一源码边界对应多个跨度时，优先匹配原子元素的对应侧边界，并根据 `affinity` 选择最大或最小候选值。
     *
     * @param point 原始 DOM 路径及字符偏移定位点。
     * @param affinity 边界归属亲和方向。
     * @return 对应的逻辑 UTF-16 偏移；若该路径或偏移未映射到任何逻辑文本则返回 `nil`。
     */
    public func logicalOffset(of point: EBookPoint, affinity: TextAffinity) -> Int? {
        guard let indices = byPath[point.path] else { return nil }
        var candidates: [Int] = []
        var atomicBoundaries: [Int] = []
        for index in indices {
            let span = spans[index]
            for (position, source) in span.sources.enumerated() where source.path == point.path &&
                (source.range.lowerBound...source.range.upperBound).contains(point.offset) {
                if span.linear {
                    candidates.append(span.logical.lowerBound + point.offset - source.range.lowerBound)
                } else if position == 0 && point.offset == source.range.lowerBound {
                    candidates.append(span.logical.lowerBound)
                    if span.atomic, affinity == .after { atomicBoundaries.append(span.logical.lowerBound) }
                } else if position == span.sources.count - 1 && point.offset == source.range.upperBound {
                    candidates.append(span.logical.upperBound)
                    if span.atomic, affinity == .before { atomicBoundaries.append(span.logical.upperBound) }
                } else {
                    candidates.append(affinity == .before ? span.logical.upperBound : span.logical.lowerBound)
                }
            }
        }
        if !atomicBoundaries.isEmpty { candidates = atomicBoundaries }
        return affinity == .before ? candidates.max() : candidates.min()
    }
}

/**
 * @brief 逐步收集 DOM 文本、执行空白折叠与段落切分并产出 `EBookText` 的构建器。
 */
public struct EBookTextBuilder {
    /**
     * @brief 创建一个空的章节文本构建器。
     */
    public init() {}

    /**
     * @brief 控制空白折叠、换行保留及 SVG/XML 空白语义的处理模式枚举。
     */
    public enum Whitespace: Int {
        /// @brief 标准 CSS `normal`：折叠空白并允许自动换行。
        case normal
        /// @brief CSS `nowrap`：折叠空白且禁止自动换行。
        case noWrap
        /// @brief CSS `pre`：保留空白与换行且禁止自动换行。
        case preformatted
        /// @brief CSS `pre-wrap`：保留空白与换行并允许自动换行，行尾空白可悬挂。
        case preWrap
        /// @brief CSS `break-spaces`：保留空白且允许在任意保留空格处断行。
        case breakSpaces
        /// @brief CSS `pre-line`：折叠连续空格但保留源码换行符。
        case preLine
        /// @brief XML `xml:space="default"` 语义。
        case xmlDefault
        /// @brief XML `xml:space="preserve"` 语义（换行与制表符转换为空格并保留）。
        case xmlPreserve

        /// @brief 指示当前模式是否允许软换行。
        public var wraps: Bool { self != .preformatted && self != .noWrap }
        /// @brief 指示行尾保留空白是否允许在排版时悬挂超出右边界。
        public var hangsAtLineEnd: Bool { self == .preWrap || self == .xmlPreserve }
        /// @brief 指示当前模式是否保留连续空格而不将其折叠。
        public var preservesSpaces: Bool {
            self == .preformatted || self == .preWrap || self == .breakSpaces || self == .xmlPreserve
        }

        /**
         * @brief 结合 CSS `white-space` 属性、`xml:space` 属性与继承值解析最终的空白处理模式。
         *
         * @param css 可选的 CSS `white-space` 声明值。
         * @param xml 可选的 `xml:space` 属性值。
         * @param inherited 从父元素继承的空白处理模式。
         * @param fallback 当 CSS 与 XML 均未指定时的回退模式，默认为 `nil`（回退到 `inherited`）。
         * @return 解析后的 `Whitespace` 模式。
         */
        public static func resolve(css: String?, xml: String?, inherited: Self, fallback: Self? = nil) -> Self {
            switch css?.lowercased() {
            case "pre": return .preformatted
            case "pre-wrap": return .preWrap
            case "break-spaces": return .breakSpaces
            case "pre-line": return .preLine
            case "nowrap": return .noWrap
            case "normal", "initial": return .normal
            case "inherit", "unset": return inherited
            default:
                switch xml {
                case "default": return .xmlDefault
                case "preserve": return .xmlPreserve
                default: return fallback ?? inherited
                }
            }
        }
    }

    /// @brief 当前已累计的逻辑文本 UTF-16 长度。
    public private(set) var length = 0
    /// @brief 是否额外记录可折叠行内空白与折叠空格位置（固定版式独立行内流使用）。
    public var tracksInlineWhitespace = false
    /// @brief 已记录的行内可折叠空白列表。
    private var inlineWhitespace: [EBookText.InlineWhitespace] = []
    /// @brief 由连续空白折叠产生的单空格偏移集合。
    private var collapsedSpaces: Set<Int> = []
    /// @brief 正在拼接的逻辑文本缓冲。
    private var text = ""
    /// @brief 正在累计的逻辑-源码映射跨度表。
    private var spans: [EBookText.Span] = []
    /// @brief 已结束的段落范围列表。
    private var paragraphs: [Range<Int>] = []
    /// @brief 段落间自动插入的块级分隔换行符偏移集合。
    private var blockBreaks: Set<Int> = []
    /// @brief 当前活跃段落的起始 UTF-16 偏移；尚未开始新段落时为 `nil`。
    private var paragraphStart: Int?
    /// @brief 暂存的待输出折叠空白源码片段列表，仅在后续出现非空白内容时合并输出单个空格。
    private var pendingSpace: [EBookText.Source] = []
    /// @brief 标记当前段落内是否已经输出过可见内容，从而允许后续空白产生待输出空格。
    private var mayAddSpace = false
    /// @brief 标记 SVG 流式文本是否待在下一段有效文本前插入换行。
    private var pendingFlowLine = false

    /**
     * @brief 向构建器追加一段来自指定 DOM 节点的原始文本。
     *
     * 当 `preservingWhitespace` 为 `true` 时原样保留字符并建立 1:1 线性映射；
     * 否则按 ASCII 可折叠空白规则执行空白折叠，并持续维护精确的 UTF-16 源码映射与任务取消检查。
     *
     * @param value 待追加的原始文本片段。
     * @param path 来源文本节点的 DOM CFI 路径。
     * @param preservingWhitespace 是否原样保留所有空白字符。
     * @param sourceOffset `value` 在其所属原始文本节点中的起始 UTF-16 偏移，默认为 `0`。
     * @throws `CancellationError` 当扫描长文本期间任务被取消时抛出。
     */
    public mutating func append(_ value: String, at path: [Int], preservingWhitespace: Bool, sourceOffset: Int = 0) throws {
        guard !value.isEmpty else { return }
        if preservingWhitespace {
            emitSpace()
            beginParagraph()
            let count = value.utf16.count
            append(value, count: count, source: .init(path: path, range: sourceOffset..<sourceOffset + count))
            mayAddSpace = true
            return
        }

        // Collapsible whitespace is ASCII, so every split is a Unicode scalar boundary.
        // Byte indices are local to this scan. CFI and layout positions stay in UTF-16.
        var input = value
        try input.withUTF8 { bytes in
            var start = 0
            var offset = sourceOffset
            while start < bytes.count {
                try Task.checkCancellation()
                let whitespace = Self.isCollapsible(bytes[start])
                var end = start + 1
                var checkedAt = start
                while end < bytes.count {
                    if end - checkedAt >= 4096 {
                        try Task.checkCancellation()
                        checkedAt = end
                    }
                    if Self.isCollapsible(bytes[end]) == whitespace {
                        end += 1
                    } else if !whitespace, !tracksInlineWhitespace, bytes[end] == 0x20,
                              end + 1 < bytes.count, !Self.isCollapsible(bytes[end + 1]) {
                        // A single interior space maps one-to-one unless fixed layout tracks it.
                        end += 2
                    } else {
                        break
                    }
                }
                if whitespace {
                    if tracksInlineWhitespace, inlineWhitespace.last?.offset != length || inlineWhitespace.last?.path != path {
                        inlineWhitespace.append(.init(offset: length, path: path))
                    }
                    let next = offset + (end - start)
                    if mayAddSpace { pendingSpace.append(.init(path: path, range: offset..<next)) }
                    offset = next
                } else {
                    emitSpace()
                    beginParagraph()
                    let run = start == 0 && end == bytes.count ? value : String(decoding: bytes[start..<end], as: UTF8.self)
                    let count = run.utf16.count
                    append(run, count: count, source: .init(path: path, range: offset..<offset + count))
                    offset += count
                    mayAddSpace = true
                }
                start = end
            }
        }
    }

    /**
     * @brief 按指定空白模式追加固定版式 XHTML 文本片段。
     *
     * 在 `.preLine` 模式下显式保留源码换行符，其余模式委托给通用 `append(_:at:preservingWhitespace:)`。
     *
     * @param value 原始 XHTML 文本片段。
     * @param path 来源文本节点的 DOM 路径。
     * @param mode 当前生效的空白处理模式。
     * @throws `CancellationError` 当任务被取消时抛出。
     */
    public mutating func appendFixedXHTML(_ value: String, at path: [Int], mode: Whitespace) throws {
        if mode == .preLine {
            try appendSegmentBreaks(value, at: path, mode: mode, onSVGPath: false)
        } else {
            try append(value, at: path, preservingWhitespace: mode.preservesSpaces)
        }
    }

    /**
     * @brief 按 SVG 空白规则（含 `<textPath>` 与流式换行状态）追加 SVG 文本片段。
     *
     * @param value 原始 SVG 文本内容。
     * @param path 来源文本节点的 DOM 路径。
     * @param mode 当前生效的空白处理模式。
     * @param onPath 文本是否排布在 SVG `<textPath>` 路径上（路径上的换行符映射为空格）。
     * @throws `CancellationError` 当任务被取消时抛出。
     */
    public mutating func appendSVG(_ value: String, at path: [Int], mode: Whitespace, onPath: Bool) throws {
        if pendingFlowLine, !value.isEmpty, mode.preservesSpaces || !value.allSatisfy(\.isWhitespace) {
            pendingFlowLine = false
            breakLine()
        }
        if mode == .normal || mode == .noWrap || (onPath && mode == .preLine) {
            try append(value, at: path, preservingWhitespace: false)
            return
        }
        try appendSegmentBreaks(value, at: path, mode: mode, onSVGPath: onPath)
    }

    /**
     * @brief 将文本按分段换行符或制表符切分，在保留原始源码偏移的前提下转换或丢弃分隔字符。
     *
     * @param value 原始文本字符串。
     * @param path 来源文本节点的 DOM 路径。
     * @param mode 空白处理模式。
     * @param onSVGPath 是否位于 SVG 路径文本上。
     * @throws `CancellationError` 当任务被取消时抛出。
     */
    private mutating func appendSegmentBreaks(_ value: String, at path: [Int], mode: Whitespace,
                                             onSVGPath: Bool) throws {
        // Preserve the original source offsets when a line feed or tab is changed or discarded.
        let input = value as NSString
        let separators = CharacterSet(charactersIn: mode == .xmlPreserve ? "\r\n\u{000C}\t" : "\r\n\u{000C}")
        let preserve = mode.preservesSpaces
        var start = 0
        while start < input.length {
            try Task.checkCancellation()
            let separator = input.rangeOfCharacter(from: separators, range: NSRange(start..<input.length))
            let end = separator.location == NSNotFound ? input.length : separator.location
            if start < end {
                try append(input.substring(with: NSRange(start..<end)), at: path,
                           preservingWhitespace: preserve, sourceOffset: start)
            }
            guard end < input.length else { break }
            let count = input.character(at: end) == 0x0d && end + 1 < input.length
                && input.character(at: end + 1) == 0x0a ? 2 : 1
            if mode != .xmlDefault {
                let space = mode == .xmlPreserve || onSVGPath
                if space { emitSpace() }
                else { pendingSpace.removeAll(keepingCapacity: true) }
                beginParagraph()
                let source = EBookText.Source(path: path, range: end..<end + count)
                let character = space ? " " : "\n"
                if count == 1 {
                    append(character, count: 1, source: source)
                } else {
                    spans.append(.init(logical: length..<length + 1, sources: [source], linear: false))
                    text += character
                    length += 1
                }
                mayAddSpace = space
            }
            start = end + count
        }
    }

    /**
     * @brief 在当前段落内显式插入一个软换行符（如 `<br>`），并丢弃其前的待折叠空白。
     */
    public mutating func breakLine() {
        pendingSpace.removeAll(keepingCapacity: true)
        beginParagraph()
        text += "\n"
        length += 1
        mayAddSpace = false
    }

    /**
     * @brief 标记当前 SVG 流式行结束，延迟至下一段有效 SVG 文本到达时再插入换行。
     */
    public mutating func finishFlowLine() {
        pendingSpace.removeAll(keepingCapacity: true)
        pendingFlowLine = true
    }

    /**
     * @brief 结束当前段落并追加一个空流式段落换行符。
     */
    public mutating func appendEmptyFlowParagraph() {
        finishParagraph()
        text += "\n"
        length += 1
    }

    /**
     * @brief 追加不可拆分的原子替代文本，为渲染的非文本元素在左右两侧建立单一可选择源码边界。
     *
     * @param value 原子元素的占位或替代文本（如公式文本或对象占位符）。
     * @param start 原子元素在 DOM 中的起始定位点。
     * @param end 原子元素在 DOM 中的结束定位点。
     * @return 该原子元素在逻辑文本中分配到的 UTF-16 范围。
     */
    public mutating func appendAtomic(_ value: String, from start: EBookPoint, to end: EBookPoint) -> Range<Int> {
        emitSpace()
        beginParagraph()
        let range = length..<length + value.utf16.count
        let boundaries = [start, end].map { EBookText.Source(path: $0.path, range: $0.offset..<$0.offset) }
        spans.append(.init(logical: range, sources: boundaries, linear: false, atomic: true))
        text += value
        length = range.upperBound
        mayAddSpace = true
        return range
    }

    /**
     * @brief 结束当前活跃段落并将其非空 UTF-16 范围记入段落表，同时重置行内待定空白状态。
     */
    public mutating func finishParagraph() {
        pendingSpace.removeAll(keepingCapacity: true)
        pendingFlowLine = false
        mayAddSpace = false
        guard let paragraphStart else { return }
        if paragraphStart < length { paragraphs.append(paragraphStart..<length) }
        self.paragraphStart = nil
    }

    /**
     * @brief 收尾最后一个段落并构建不可变的 `EBookText` 结果对象。
     *
     * @return 包含完整逻辑文本、段落表与双向源码映射的 `EBookText`。
     */
    public mutating func finish() -> EBookText {
        finishParagraph()
        return EBookText(string: text, length: length, paragraphs: paragraphs, paragraphSeparators: blockBreaks,
                              collapsedSpaces: collapsedSpaces, inlineWhitespace: inlineWhitespace, spans: spans)
    }

    /**
     * @brief 计算自指定起始位置到当前构建末尾的有效内容范围，自动跳过位于起点处的段落分隔换行符。
     *
     * @param start 元素开始构建时记录的 `length` 值。
     * @return 去除前导块级分隔符后的 UTF-16 范围。
     */
    public func contentRange(from start: Int) -> Range<Int> {
        let lower = start < length && blockBreaks.contains(start) ? start + 1 : start
        return lower..<length
    }

    /**
     * @brief 若尚未开启当前段落，则开启新段落并在非首段之前插入块级换行分隔符。
     */
    private mutating func beginParagraph() {
        guard paragraphStart == nil else { return }
        if !paragraphs.isEmpty {
            blockBreaks.insert(length)
            text += "\n"
            length += 1
        }
        paragraphStart = length
    }

    /**
     * @brief 将暂存的可折叠空白列表合并输出为逻辑文本中的单个空格字符，并记录其源码跨度。
     */
    private mutating func emitSpace() {
        guard let first = pendingSpace.first else { return }
        if tracksInlineWhitespace { collapsedSpaces.insert(length) }
        if pendingSpace.count == 1, first.range.count == 1 {
            append(" ", count: 1, source: first)
        } else {
            spans.append(.init(logical: length..<length + 1, sources: pendingSpace, linear: false))
            text += " "
            length += 1
        }
        pendingSpace.removeAll(keepingCapacity: true)
    }

    /**
     * @brief 追加一段与源码 1:1 线性对应的文本，并尽可能与前一条同路径相邻线性跨度合并。
     *
     * @param value 待追加的字符串内容。
     * @param count `value` 的 UTF-16 代码单元数量。
     * @param source 对应的原始 DOM 源码切片。
     */
    private mutating func append(_ value: String, count: Int, source: EBookText.Source) {
        let end = length + count
        if let last = spans.indices.last, spans[last].linear, spans[last].logical.upperBound == length,
           spans[last].sources[0].path == source.path, spans[last].sources[0].range.upperBound == source.range.lowerBound {
            spans[last].logical = spans[last].logical.lowerBound..<end
            spans[last].sources[0].range = spans[last].sources[0].range.lowerBound..<source.range.upperBound
        } else {
            spans.append(.init(logical: length..<end, sources: [source], linear: true))
        }
        text += value
        length = end
    }

    /**
     * @brief 判断单个 UTF-8 字节是否为 CSS/HTML 可折叠 ASCII 空白（空格、制表、换行、换页、回车）。
     *
     * @param unit 待检查的 UTF-8 字节。
     * @return 若为可折叠空白则返回 `true`。
     */
    private static func isCollapsible(_ unit: UInt8) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0a || unit == 0x0c || unit == 0x0d
    }
}
