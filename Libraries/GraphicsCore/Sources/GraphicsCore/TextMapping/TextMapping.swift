/**
 * @file TextMapping.swift
 * @brief 定义字形簇、文本插入点以及源文本与已定位字形串之间的双向映射结构。
 */

/**
 * @brief 表示源文本范围与单个字形串中连续字形区间之间的簇级对应关系。
 */
public struct GlyphCluster: Sendable {
    /// @brief 该字形簇对应的源文本范围。
    public let source: TextRange
    /// @brief 字形所在字形串在 `runs` 数组中的下标。
    public let runIndex: Int
    /// @brief 该簇在目标字形串中的半开字形索引区间。
    public let glyphRange: Range<Int>

    /**
     * @brief 初始化源文本范围与字形区间的簇映射记录。
     *
     * @param source 对应的源文本范围。
     * @param runIndex 目标字形串的下标。
     * @param glyphRange 目标字形串中的字形索引半开区间。
     */
    public init(source: TextRange, runIndex: Int, glyphRange: Range<Int>) {
        self.source = source
        self.runIndex = runIndex
        self.glyphRange = glyphRange
    }
}

/**
 * @brief 表示绑定到源文本位置、亲和度与二维空间坐标的文本插入点。
 */
public struct TextCaret: Sendable {
    /// @brief 插入点对应的零长度源文本位置。
    public let point: TextRange
    /// @brief 插入点的字符亲和度方向。
    public let affinity: TextAffinity
    /// @brief 插入点在二维布局空间中的坐标位置。
    public let position: Point2D

    /**
     * @brief 初始化文本插入点记录。
     *
     * @param point 零长度源文本位置。
     * @param affinity 插入点亲和度方向。
     * @param position 插入点在二维空间中的坐标。
     */
    public init(point: TextRange, affinity: TextAffinity, position: Point2D) {
        self.point = point
        self.affinity = affinity
        self.position = position
    }

    /**
     * @brief 校验插入点坐标是否有限，且其文本位置是否严格对齐扩展字素簇边界。
     *
     * @throws TextIndexError.invalidMapping 当坐标包含非有限值或 `point` 非零长度时抛出。
     * @throws TextIndexError.splitGrapheme 当 `point` 落在扩展字素簇内部时抛出。
     */
    func validate() throws {
        guard position.x.isFinite, position.y.isFinite else { throw TextIndexError.invalidMapping }
        guard try point.source.caret(at: point, affinity: affinity) == point else {
            throw TextIndexError.splitGrapheme
        }
    }
}

/**
 * @brief 为 `TextRange` 序列提供去重与逻辑顺序排序扩展。
 */
extension Sequence where Element == TextRange {
    /**
     * @brief 对文本范围序列去重，并按起点优先、终点次之的逻辑顺序升序排列。
     *
     * @return 去重且按逻辑顺序排序后的文本范围数组。
     */
    func logicalOrder() -> [TextRange] {
        Set(self).sorted {
            ($0.bounds.lowerBound, $0.bounds.upperBound) < ($1.bounds.lowerBound, $1.bounds.upperBound)
        }
    }
}

/**
 * @brief 封装字形串列表、源文本覆盖区间、字形簇与插入点集合，提供文本与字形间的双向查询。
 */
public struct TextMapping: Sendable {
    /// @brief 参与映射的所有已定位字形串。
    public let runs: [GlyphRun]
    /// @brief 该映射覆盖的源文本总范围，同时确定统一的源映射与编码单位。
    public let coverage: TextRange
    /// @brief 源文本范围与字形串字形区间之间的簇映射列表。
    public let clusters: [GlyphCluster]
    /// @brief 覆盖范围内记录的合法插入点列表。
    public let carets: [TextCaret]

    /**
     * @brief 校验给定文本范围与覆盖范围同源同单位，且完全包含在覆盖区间之内。
     *
     * @param range 待校验的文本范围。
     * @param coverage 参照的源文本覆盖范围。
     * @throws TextIndexError.wrongSource 当两者的源映射实例不同时抛出。
     * @throws TextIndexError.invalidMapping 当两者的索引编码单位不同时抛出。
     * @throws TextIndexError.outOfBounds 当区间超出 `coverage` 边界时抛出。
     */
    private static func check(_ range: TextRange, within coverage: TextRange) throws {
        try coverage.checkDomain(of: range)
        guard range.bounds.lowerBound >= coverage.bounds.lowerBound,
              range.bounds.upperBound <= coverage.bounds.upperBound else { throw TextIndexError.outOfBounds }
    }

    /**
     * @brief 校验全部字形簇与插入点的域、边界及字素对齐约束后构造文本映射。
     *
     * @param runs 已定位的字形串列表。
     * @param coverage 该映射覆盖的源文本总范围。
     * @param clusters 字形簇列表，每项须拥有非空字形区间且索引位于对应字形串有效边界内。
     * @param carets 插入点列表，每项须位于 `coverage` 范围内并通过合法性校验。
     * @throws TextIndexError 当源文本范围跨源、单位不匹配或越界，字形串索引无效，或字形区间为空或越界时抛出。插入点还须坐标有限、范围为空且对齐扩展字素簇边界。
     */
    public init(runs: [GlyphRun], coverage: TextRange, clusters: [GlyphCluster], carets: [TextCaret]) throws {
        for cluster in clusters {
            try Self.check(cluster.source, within: coverage)
            guard !cluster.glyphRange.isEmpty else { throw TextIndexError.invalidMapping }
            guard runs.indices.contains(cluster.runIndex), cluster.glyphRange.lowerBound >= 0,
                  cluster.glyphRange.upperBound <= runs[cluster.runIndex].glyphs.count else {
                throw TextIndexError.outOfBounds
            }
        }
        for caret in carets {
            try Self.check(caret.point, within: coverage)
            try caret.validate()
        }
        self.runs = runs
        self.coverage = coverage
        self.clusters = clusters
        self.carets = carets
    }

    /**
     * @brief 查询与指定源文本范围重叠的所有字形簇，并按字形串下标与字形起点升序返回。
     *
     * @param range 查询用的源文本范围（内部会自动转换至 `coverage.unit`）。
     * @return 按 `(runIndex, glyphRange.lowerBound)` 升序排列的重叠字形簇数组；若输入范围为空则返回空数组。
     * @throws TextIndexError 当查询范围跨源、越界或超出 `coverage` 覆盖区间时抛出。
     */
    public func clusters(overlapping range: TextRange) throws -> [GlyphCluster] {
        let query = try coverage.source.convert(range, to: coverage.unit)
        try Self.check(query, within: coverage)
        guard !query.bounds.isEmpty else { return [] }
        return clusters.filter { !$0.source.bounds.isEmpty && $0.source.bounds.overlaps(query.bounds) }
            .sorted { ($0.runIndex, $0.glyphRange.lowerBound) < ($1.runIndex, $1.glyphRange.lowerBound) }
    }

    /**
     * @brief 反向查询指定字形串中单个字形对应的所有源文本范围。
     *
     * @param runIndex 目标字形串在 `runs` 中的下标。
     * @param glyphIndex 目标字形在对应字形串 `glyphs` 中的下标。
     * @return 去重并按逻辑顺序排列的源文本范围数组。
     * @throws TextIndexError.outOfBounds 当 `runIndex` 或 `glyphIndex` 越界时抛出。
     */
    public func sources(runIndex: Int, glyphIndex: Int) throws -> [TextRange] {
        guard runs.indices.contains(runIndex), runs[runIndex].glyphs.indices.contains(glyphIndex) else {
            throw TextIndexError.outOfBounds
        }
        return clusters.lazy.filter { $0.runIndex == runIndex && $0.glyphRange.contains(glyphIndex) }
            .map(\.source).logicalOrder()
    }
}
