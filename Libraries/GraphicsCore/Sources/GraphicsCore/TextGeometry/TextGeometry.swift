/**
 * @file TextGeometry.swift
 * @brief 定义文本命中测试结果、选区轮廓几何以及文本几何查询协议。
 */

/**
 * @brief 表示二维点对文本布局执行命中测试后的结果。
 */
public struct TextHit: Sendable {
    /// @brief 命中位置对应的文本插入点。
    public let caret: TextCaret
    /// @brief 与命中位置关联的源文本范围列表。
    public let sources: [TextRange]
    /// @brief 查询点是否落在文本实际包围区域内部（`false` 表示最近邻回退命中）。
    public let inside: Bool

    /**
     * @brief 校验插入点及源范围域一致性并构造文本命中结果。
     *
     * @param caret 命中对应的插入点，须具备有限坐标且对齐扩展字素簇边界。
     * @param sources 与命中关联的源文本范围列表，每项须与 `caret.point` 同源且同单位。
     * @param inside 查询点是否位于文本内部区域。
     * @throws TextIndexError 当插入点非法、切分字素簇，或源范围与插入点所属源映射/索引单位不一致时抛出。
     */
    public init(caret: TextCaret, sources: [TextRange], inside: Bool) throws {
        try caret.validate()
        for source in sources { try caret.point.checkDomain(of: source) }
        self.caret = caret
        self.sources = sources
        self.inside = inside
    }
}

/**
 * @brief 表示单个源文本范围在二维空间中对应的选区高亮多边形轮廓集合。
 */
public struct TextSelectionGeometry: Sendable {
    /// @brief 该选区几何对应的非空源文本范围。
    public let range: TextRange
    /// @brief 描述选区高亮区域的多边形轮廓顶点序列集合（每个轮廓至少包含 3 个有限顶点）。
    public let contours: [[Point2D]]

    /**
     * @brief 校验选区范围与多边形轮廓合法性并构造选区几何。
     *
     * @param range 非空源文本范围。
     * @param contours 非空多边形轮廓列表，每个轮廓至少包含 3 个坐标有限的二维顶点。
     * @throws TextIndexError.invalidMapping 当文本范围为空、轮廓列表为空，或任意轮廓顶点数少于 3 或含非有限坐标时抛出。
     */
    public init(range: TextRange, contours: [[Point2D]]) throws {
        guard !range.bounds.isEmpty, !contours.isEmpty,
              contours.allSatisfy({ $0.count >= 3 && $0.allSatisfy { $0.x.isFinite && $0.y.isFinite } })
        else { throw TextIndexError.invalidMapping }
        self.range = range
        self.contours = contours
    }
}

/**
 * @brief 定义已排版文本的命中测试、插入点定位与选区几何查询接口。
 */
public protocol TextGeometry: Sendable {
    /// @brief 该几何对象所关联的文本与字形映射。
    var mapping: TextMapping { get }

    /**
     * @brief 对给定二维坐标执行文本命中测试。
     *
     * @param point 待检测的二维点坐标。
     * @param nearest 未直接落在文本内部时，是否回退返回最近的插入点命中结果。
     * @return 命中的 `TextHit` 结果；未命中且不启用或无法回退时返回 `nil`。
     * @throws 当坐标非法或底层映射/几何查询失败时抛出错误。
     */
    func hitTest(_ point: Point2D, nearest: Bool) throws -> TextHit?

    /**
     * @brief 查询指定零长度文本位置处对应的一个或多个可视插入点。
     *
     * @param point 零长度源文本位置范围。
     * @return 对应位置的文本插入点数组（双向文本边界等场景下可能返回多个插入点）。
     * @throws 当文本位置跨源、越界、非零长度或切分字素簇时抛出错误。
     */
    func carets(at point: TextRange) throws -> [TextCaret]

    /**
     * @brief 计算给定源文本范围对应的选区高亮几何列表。
     *
     * @param range 待查询的源文本范围。
     * @return 与该范围对应的选区几何片段数组。
     * @throws 当文本范围跨源、越界或非法时抛出错误。
     */
    func selection(_ range: TextRange) throws -> [TextSelectionGeometry]
}
