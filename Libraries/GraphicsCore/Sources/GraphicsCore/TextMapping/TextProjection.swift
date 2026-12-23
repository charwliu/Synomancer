/**
 * @file TextProjection.swift
 * @brief 定义源文本与目标文本之间的分段投影关系及正反向位置与范围投影算法。
 */

/**
 * @brief 表示源文本范围与目标文本范围之间的一条对应投影段。
 */
public struct ProjectionSegment: Sendable {
    /// @brief 投影段的源侧文本范围（`source`）与目标侧文本范围（`target`）。
    public let source, target: TextRange

    /**
     * @brief 校验并初始化单条文本投影段，要求源范围与目标范围不能同时为空。
     *
     * @param source 源侧文本范围。
     * @param target 目标侧文本范围。
     * @throws TextIndexError.invalidMapping 当 `source` 与 `target` 同时为空区间时抛出。
     */
    public init(source: TextRange, target: TextRange) throws {
        guard !source.bounds.isEmpty || !target.bounds.isEmpty else { throw TextIndexError.invalidMapping }
        self.source = source
        self.target = target
    }
}

/**
 * @brief 由一组域一致的投影段组成的双向文本投影映射，支持范围与插入点的正反向换算。
 */
public struct TextProjection: Sendable {
    /// @brief 构成该投影关系的分段映射列表。
    public let segments: [ProjectionSegment]

    /**
     * @brief 校验所有投影段在源侧与目标侧各自的域一致性后构造文本投影。
     *
     * @param segments 投影段数组；所有元素的 `source` 须同源同单位，所有元素的 `target` 亦须同源同单位。
     * @throws TextIndexError 当任意投影段的源侧或目标侧存在跨源或编码单位不一致时抛出。
     */
    public init(_ segments: [ProjectionSegment]) throws {
        if let first = segments.first {
            for item in segments.dropFirst() {
                try first.source.checkDomain(of: item.source)
                try first.target.checkDomain(of: item.target)
            }
        }
        self.segments = segments
    }

    /**
     * @brief 将源侧文本范围或零长度位置正向投影到目标侧文本空间。
     *
     * @param input 源侧的文本范围或零长度位置。
     * @param affinity 投影零长度位置时在段边界与零长度段处采用的亲和度方向。
     * @return 去重并按逻辑顺序排列的目标侧投影范围数组。
     * @throws TextIndexError 当输入范围与源侧域不匹配或越界时抛出。
     */
    public func forward(_ input: TextRange, affinity: TextAffinity) throws -> [TextRange] {
        try project(input, affinity, from: \.source, to: \.target)
    }

    /**
     * @brief 将目标侧文本范围或零长度位置反向投影回源侧文本空间。
     *
     * @param input 目标侧的文本范围或零长度位置。
     * @param affinity 投影零长度位置时在段边界与零长度段处采用的亲和度方向。
     * @return 去重并按逻辑顺序排列的源侧投影范围数组。
     * @throws TextIndexError 当输入范围与目标侧域不匹配或越界时抛出。
     */
    public func reverse(_ input: TextRange, affinity: TextAffinity) throws -> [TextRange] {
        try project(input, affinity, from: \.target, to: \.source)
    }

    /**
     * @brief 按指定方向键路径执行分段文本范围或零长度位置的通用投影计算。
     *
     * @param input 输入侧的文本范围或零长度位置。
     * @param affinity 零长度位置在段边界与零长度段处使用的亲和度策略。
     * @param from 输入侧范围在 `ProjectionSegment` 上的键路径。
     * @param to 输出侧范围在 `ProjectionSegment` 上的键路径。
     * @return 去重并按逻辑顺序排列的输出侧文本范围数组；当无任何投影段时返回空数组。
     * @throws TextIndexError 当输入范围转换或输出零长度范围构造失败时抛出。
     */
    private func project(_ input: TextRange, _ affinity: TextAffinity,
                         from: KeyPath<ProjectionSegment, TextRange>,
                         to: KeyPath<ProjectionSegment, TextRange>) throws -> [TextRange] {
        guard let domain = segments.first?[keyPath: from] else { return [] }
        let query = try domain.source.convert(input, to: domain.unit).bounds
        var results = [TextRange]()
        for segment in segments {
            let span = segment[keyPath: from].bounds
            let output = segment[keyPath: to]
            if !query.isEmpty {
                if !span.isEmpty && span.overlaps(query) { results.append(output) }
                continue
            }
            let point = query.lowerBound
            guard point >= span.lowerBound, point <= span.upperBound else { continue }
            if !span.isEmpty {
                if affinity == .upstream && point == span.lowerBound { continue }
                if affinity == .downstream && point == span.upperBound { continue }
            }
            let useStart = span.isEmpty ? affinity == .upstream :
                point == span.lowerBound || (point < span.upperBound && affinity == .upstream)
            let offset = useStart ? output.bounds.lowerBound : output.bounds.upperBound
            results.append(try output.source.range(offset..<offset, in: output.unit))
        }
        return results.logicalOrder()
    }
}
