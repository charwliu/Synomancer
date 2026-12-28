/**
 * @file TextIndexMap.swift
 * @brief 定义文本索引单位、错误类型、插入点亲和度、带源校验的文本范围以及多编码偏移映射表。
 */

/**
 * @brief 表示文本偏移量所采用的编码计数单位。
 */
public enum TextIndexUnit: Hashable, Sendable {
    /// @brief 以 UTF-8 字节为索引单位。
    case utf8
    /// @brief 以 UTF-16 码元为索引单位。
    case utf16
    /// @brief 以 Unicode 标量为索引单位。
    case unicodeScalar
}

/**
 * @brief 表示文本索引换算、范围校验、映射或几何查询过程中可能抛出的错误。
 */
public enum TextIndexError: Error {
    /// @brief 参与操作的文本范围不属于同一个 `TextIndexMap` 实例。
    case wrongSource
    /// @brief 偏移量、范围端点或字形索引超出有效边界。
    case outOfBounds
    /// @brief 给定偏移量落在单个 Unicode 标量内部，未对齐标量边界。
    case splitScalar
    /// @brief 给定插入点落在扩展字素簇内部，未对齐字素边界。
    case splitGrapheme
    /// @brief 文本映射、范围、投影或选区几何违反一致性、非空或有限值约束。
    case invalidMapping
    /// @brief 请求的文本索引或几何能力当前不可用。
    case unavailable
}

/**
 * @brief 描述插入点在字素簇或投影段边界处的归属与吸附方向。
 */
public enum TextAffinity: Sendable {
    /// @brief 向上游（前驱文本方向）归属或吸附。
    case upstream
    /// @brief 向下游（后继文本方向）归属或吸附。
    case downstream
}

/**
 * @brief 表示绑定到特定 `TextIndexMap` 与编码单位的已校验半开文本偏移区间。
 */
public struct TextRange: Hashable, Sendable {
    /// @brief 该范围所属的源文本索引映射实例。
    public let source: TextIndexMap
    /// @brief `bounds` 所采用的索引编码单位。
    public let unit: TextIndexUnit
    /// @brief 在 `unit` 单位下的半开偏移区间。
    public let bounds: Range<Int>

    /**
     * @brief 内部初始化已完成边界校验的文本范围。
     *
     * @param source 所属的文本索引映射。
     * @param unit 索引编码单位。
     * @param bounds 半开偏移区间。
     */
    fileprivate init(source: TextIndexMap, unit: TextIndexUnit, bounds: Range<Int>) {
        self.source = source
        self.unit = unit
        self.bounds = bounds
    }

    /**
     * @brief 校验另一个文本范围是否与当前范围同源且使用相同的索引编码单位。
     *
     * @param other 待校验的另一个文本范围。
     * @throws TextIndexError.wrongSource 当两者的 `source` 不是同一对象实例时抛出。
     * @throws TextIndexError.invalidMapping 当两者的 `unit` 编码单位不一致时抛出。
     */
    func checkDomain(of other: TextRange) throws {
        guard source === other.source else { throw TextIndexError.wrongSource }
        guard unit == other.unit else { throw TextIndexError.invalidMapping }
    }
}

/**
 * @brief 为升序整数数组提供二分下界查找辅助方法。
 */
private extension Array where Element == Int {
    /**
     * @brief 在非降序数组中查找首个大于等于目标值的元素下标。
     *
     * @param value 目标查找值。
     * @return 满足 `self[i] >= value` 的最小下标；若所有元素均小于目标值则返回 `count`。
     */
    func lowerBound(_ value: Int) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if self[mid] < value { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}

/**
 * @brief 为不可变字符串提供 UTF-8、UTF-16、Unicode 标量与扩展字素簇之间的精确偏移换算与边界校验。
 */
public final class TextIndexMap: Hashable, Sendable {
    /// @brief 被建立索引映射的原始不可变字符串。
    public let text: String
    /**
     * @brief 预计算的 UTF-8 字节偏移表（`bytes`）、UTF-16 码元偏移表（`codeUnits`）与扩展字素簇起始标量索引表（`graphemeStarts`）。
     *
     * @note 各表均包含末尾哨兵值；Unicode 标量偏移直接对应 `bytes` 与 `codeUnits` 的数组下标。
     */
    private let bytes, codeUnits, graphemeStarts: [Int]

    /**
     * @brief 为给定字符串构建多编码偏移表与扩展字素簇边界表。
     *
     * @param text 待建立索引映射的源文本。
     */
    public init(_ text: String) {
        // A bridged NSString can scan from the start for every UTF-8 offset.
        // Materialize once before indexing so glyph clusters can slice by byte.
        var text = text
        text.makeContiguousUTF8()
        self.text = text
        var bytes = [0], units = [0], starts = [0]
        for character in text {
            for scalar in character.unicodeScalars {
                bytes.append(bytes[bytes.count - 1] + scalar.utf8.count)
                units.append(units[units.count - 1] + scalar.utf16.count)
            }
            starts.append(bytes.count - 1)
        }
        self.bytes = bytes
        codeUnits = units
        graphemeStarts = starts
    }

    /**
     * @brief 按引用标识判断两个文本索引映射是否为同一实例。
     *
     * @param lhs 左侧文本索引映射实例。
     * @param rhs 右侧文本索引映射实例。
     * @return 当两者为同一对象引用时返回 `true`，否则返回 `false`。
     */
    public static func == (lhs: TextIndexMap, rhs: TextIndexMap) -> Bool { lhs === rhs }

    /**
     * @brief 使用对象标识符将当前实例混入哈希计算器。
     *
     * @param hasher 目标哈希计算器。
     */
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    /**
     * @brief 将指定编码单位下的偏移量换算为对应的 Unicode 标量索引，并校验边界与标量对齐。
     *
     * @param offset 指定单位下的偏移量。
     * @param unit 偏移量所使用的编码单位。
     * @return 对应的 Unicode 标量索引（允许等于末尾哨兵位置）。
     * @throws TextIndexError.outOfBounds 当偏移量为负或超过文本末尾时抛出。
     * @throws TextIndexError.splitScalar 当偏移量落在多字节或代理对标量内部时抛出。
     */
    private func scalar(_ offset: Int, in unit: TextIndexUnit) throws -> Int {
        guard offset >= 0 else { throw TextIndexError.outOfBounds }
        if unit == .unicodeScalar {
            guard offset < bytes.count else { throw TextIndexError.outOfBounds }
            return offset
        }
        let offsets = unit == .utf8 ? bytes : codeUnits
        let index = offsets.lowerBound(offset)
        guard index < offsets.count else { throw TextIndexError.outOfBounds }
        guard offsets[index] == offset else { throw TextIndexError.splitScalar }
        return index
    }

    /**
     * @brief 将合法的 Unicode 标量索引区间转换并封装为指定编码单位的 `TextRange`。
     *
     * @param scalars 合法的 Unicode 标量半开索引区间。
     * @param unit 目标索引编码单位。
     * @return 绑定到当前映射与目标单位的文本范围。
     */
    private func mapped(_ scalars: Range<Int>, to unit: TextIndexUnit) -> TextRange {
        func offset(_ index: Int) -> Int {
            switch unit {
            case .unicodeScalar: index
            case .utf8: bytes[index]
            case .utf16: codeUnits[index]
            }
        }
        return TextRange(source: self, unit: unit, bounds: offset(scalars.lowerBound)..<offset(scalars.upperBound))
    }

    /**
     * @brief 校验给定偏移区间在指定编码单位下的合法性，并创建绑定到当前映射的 `TextRange`。
     *
     * @param bounds 待校验的半开偏移区间。
     * @param unit 偏移区间使用的编码单位。
     * @return 已校验的文本范围。
     * @throws TextIndexError.outOfBounds 当区间端点越界时抛出。
     * @throws TextIndexError.splitScalar 当区间端点未对齐 Unicode 标量边界时抛出。
     */
    public func range(_ bounds: Range<Int>, in unit: TextIndexUnit) throws -> TextRange {
        _ = try scalar(bounds.lowerBound, in: unit)
        _ = try scalar(bounds.upperBound, in: unit)
        return TextRange(source: self, unit: unit, bounds: bounds)
    }

    /**
     * @brief 将属于当前映射的文本范围转换为目标编码单位表示。
     *
     * @param range 待转换的源文本范围。
     * @param unit 目标索引编码单位。
     * @return 使用目标编码单位表示的等价文本范围；若单位未改变则直接返回原范围。
     * @throws TextIndexError.wrongSource 当 `range` 不属于当前 `TextIndexMap` 实例时抛出。
     * @throws TextIndexError 当范围端点越界或未对齐标量边界时抛出。
     */
    public func convert(_ range: TextRange, to unit: TextIndexUnit) throws -> TextRange {
        guard range.source === self else { throw TextIndexError.wrongSource }
        if range.unit == unit { return range }
        let lo = try scalar(range.bounds.lowerBound, in: range.unit)
        let hi = try scalar(range.bounds.upperBound, in: range.unit)
        return mapped(lo..<hi, to: unit)
    }

    /**
     * @brief 返回与给定文本范围重叠的所有扩展字素簇范围，并保持输入范围的编码单位。
     *
     * @param range 查询用的源文本范围。
     * @return 按顺序排列的重叠扩展字素簇范围列表；若输入范围为空则返回空数组。
     * @throws TextIndexError 当输入范围跨源、越界或未对齐标量边界时抛出。
     */
    public func graphemes(overlapping range: TextRange) throws -> [TextRange] {
        let span = try convert(range, to: .unicodeScalar).bounds
        guard !span.isEmpty else { return [] }
        let first = graphemeStarts.lowerBound(span.lowerBound + 1) - 1
        let end = graphemeStarts.lowerBound(span.upperBound)
        return (first..<end).map { mapped(graphemeStarts[$0]..<graphemeStarts[$0 + 1], to: range.unit) }
    }

    /**
     * @brief 将零长度文本位置按给定亲和度吸附到合法的扩展字素簇边界。
     *
     * @param point 零长度源文本位置范围。
     * @param affinity 位置位于字素簇内部时，控制吸附至该字素簇起点（`.upstream`）或终点（`.downstream`）。
     * @return 对齐到字素簇边界的零长度文本范围，保持与 `point` 相同的索引单位。
     * @throws TextIndexError.invalidMapping 当 `point` 非零长度时抛出。
     * @throws TextIndexError 当 `point` 跨源、越界或未对齐标量边界时抛出。
     */
    public func caret(at point: TextRange, affinity: TextAffinity) throws -> TextRange {
        let span = try convert(point, to: .unicodeScalar).bounds
        guard span.isEmpty else { throw TextIndexError.invalidMapping }
        let index = graphemeStarts.lowerBound(span.lowerBound)
        if graphemeStarts[index] == span.lowerBound { return point }
        let target = graphemeStarts[affinity == .upstream ? index - 1 : index]
        return mapped(target..<target, to: point.unit)
    }
}
