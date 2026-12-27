/**
 * @file PathMeasure.swift
 * @brief 实现二维矢量路径的离散化展平、紧致包围盒计算、弧长采样、点包含判定及描边包围盒估算。
 */

/**
 * @brief 为 `Point2D` 提供路径展平与采样所需的私有线性插值与欧氏距离计算方法。
 */
private extension Point2D {
    /**
     * @brief 在当前点与目标点之间按参数 `t` 执行线性插值。
     *
     * @param other 目标点。
     * @param t 插值系数，默认为 `0.5`（中点）。
     * @return 插值后的二维点。
     */
    func mix(_ other: Self, _ t: Double = 0.5) -> Self {
        Self(x: x + (other.x - x) * t, y: y + (other.y - y) * t)
    }

    /**
     * @brief 以防溢出缩放方式计算当前点到另一点的欧氏距离。
     *
     * @param other 目标点。
     * @return 两点间的有限欧氏距离。
     * @throws GraphicsValueError.nonFinite 当距离结果溢出为非有限值时抛出。
     */
    func distance(_ other: Self) throws -> Double {
        let dx = abs(other.x - x), dy = abs(other.y - y)
        let scale = max(dx, dy)
        if scale == 0 { return 0 }
        let ratio = min(dx, dy) / scale
        let length = scale * (1 + ratio * ratio).squareRoot()
        try requireFinite(length)
        return length
    }
}

/**
 * @brief 表示路径展平后的一条有向直线段及其在整条路径上的累计弧长区间。
 */
private struct Edge: Sendable {
    /// @brief 分别表示线段起点 `from` 与终点 `to`。
    let from, to: Point2D
    /// @brief 分别表示该线段在整条路径上的起始累计弧长 `start` 与结束累计弧长 `end`。
    let start, end: Double
}

/**
 * @brief 内部路径构建器，负责在工作量配额内计算精确极值包围盒并将曲线自适应展平为线段集合。
 */
private struct PathBuilder {
    /// @brief 展平后的显式路径线段列表，用于弧长采样与命中测试。
    var edges: [Edge] = []
    /// @brief 开放子路径用于填充包含判定的隐式闭合边列表。
    var closures: [Edge] = []
    /// @brief 当前累计的路径总弧长。
    var length = 0.0
    /// @brief 当前已记录几何点的最小坐标边界。
    var low = Point2D(x: .infinity, y: .infinity)
    /// @brief 当前已记录几何点的最大坐标边界。
    var high = Point2D(x: -.infinity, y: -.infinity)
    /// @brief 剩余允许执行的路径元素与曲线细分工作量配额。
    var work = 1 << 20

    /**
     * @brief 校验指定点并将其纳入路径包围盒范围。
     *
     * @param p 待纳入包围盒的二维点。
     * @throws GraphicsValueError.nonFinite 当点坐标非有限时抛出。
     */
    mutating func include(_ p: Point2D) throws {
        try p.validate()
        low = Point2D(x: min(low.x, p.x), y: min(low.y, p.y))
        high = Point2D(x: max(high.x, p.x), y: max(high.y, p.y))
    }

    /**
     * @brief 追加一条非退化直线段并累加路径总长度。
     *
     * @param p 线段起点。
     * @param q 线段终点；若与 `p` 相等则忽略。
     * @throws GraphicsValueError.nonFinite 当线段长度或累计长度非有限时抛出。
     * @throws GraphicsValueError.outOfRange 当浮点精度导致累计长度无法严格递增时抛出。
     */
    mutating func append(_ p: Point2D, _ q: Point2D) throws {
        if p == q { return }
        let end = try length + p.distance(q)
        try requireFinite(end)
        guard end > length else { throw GraphicsValueError.outOfRange }
        edges.append(Edge(from: p, to: q, start: length, end: end))
        length = end
    }

    /**
     * @brief 求解二次或三次贝塞尔曲线各轴导数根以更新精确包围盒，并递归展平为线段。
     *
     * @note 贝塞尔曲线在每个坐标轴上于相邻导数根之间保持单调，因此极值必然出现在端点或 `(0, 1)` 内的导数根处。
     * @param points 贝塞尔曲线控制点数组（3 个点表示二次曲线，4 个点表示三次曲线）。
     * @param tolerance 允许的最大弦偏离与回退容差。
     * @throws GraphicsValueError.nonFinite 当控制点或导数系数非有限时抛出。
     * @throws ResourceError.limitExceeded 当展平细分深度或总工作量超过配额时抛出。
     */
    mutating func curve(_ points: [Point2D], tolerance: Double?) throws {
        for p in points { try p.validate() }
        for axis in [\Point2D.x, \Point2D.y] {
            let v = points.map { $0[keyPath: axis] }
            let u = v[1] - v[0], w = v[2] - v[1]
            let z = v.count == 4 ? v[3] - v[2] : 0
            try requireFinite(u, w, z)
            let scale = max(abs(u), abs(w), abs(z))
            if scale == 0 { continue }
            let c = u / scale, m = w / scale
            let a = v.count == 4 ? c - 2 * m + z / scale : 0
            let b = v.count == 4 ? 2 * (m - c) : m - c
            let roots: [Double]
            if a == 0 {
                roots = b == 0 ? [] : [-c / b]
            } else {
                let discriminant = b * b - 4 * a * c
                if discriminant < 0 { continue }
                let root = discriminant.squareRoot()
                let q = -0.5 * (b + (b < 0 ? -root : root))
                roots = q == 0 ? [0] : [q / a, c / q]
            }
            for t in roots where t > 0 && t < 1 {
                let p = points[0].mix(points[1], t), q = points[1].mix(points[2], t)
                let r = p.mix(q, t)
                try include(points.count == 3 ? r : r.mix(q.mix(points[2].mix(points[3], t), t), t))
            }
        }
        if let tolerance { try flatten(points, tolerance: tolerance, depth: 0) }
    }

    /**
     * @brief 使用 de Casteljau 二分细分法在给定容差内将贝塞尔曲线展平为直线段序列。
     *
     * @param p 当前子曲线的控制点数组（长度为 3 或 4）。
     * @param tolerance 展平允许的最大偏离与弦长差容差。
     * @param depth 当前递归细分深度（最大不超过 32）。
     * @throws ResourceError.limitExceeded 当剩余工作量耗尽或递归深度超过 32 时抛出。
     * @throws GraphicsValueError 当几何计算出现非有限值或长度无法严格递增时抛出。
     */
    mutating func flatten(_ p: [Point2D], tolerance: Double, depth: Int) throws {
        guard work > 0, depth <= 32 else { throw ResourceError.limitExceeded }
        work -= 1
        let n = p.count - 1
        // Bound both lateral deviation and backtracking along the chord.
        var polygon = 0.0, deviation = 0.0
        for i in 1...n {
            polygon += try p[i - 1].distance(p[i])
            if i < n {
                let chord = p[0].mix(p[n], Double(i) / Double(n))
                deviation = max(deviation, try p[i].distance(chord))
            }
        }
        try requireFinite(polygon)
        if polygon == 0 { return }
        // A nonconstant loop needs at least two edges, even at coarse tolerance.
        if p[0] != p[n], deviation <= tolerance, polygon - (try p[0].distance(p[n])) <= tolerance {
            try append(p[0], p[n])
            return
        }
        let a = p[0].mix(p[1]), b = p[1].mix(p[2]), ab = a.mix(b)
        if n == 2 {
            try flatten([p[0], a, ab], tolerance: tolerance, depth: depth + 1)
            try flatten([ab, b, p[2]], tolerance: tolerance, depth: depth + 1)
        } else {
            let c = p[2].mix(p[3]), bc = b.mix(c), center = ab.mix(bc)
            try flatten([p[0], a, ab, center], tolerance: tolerance, depth: depth + 1)
            try flatten([center, bc, c, p[3]], tolerance: tolerance, depth: depth + 1)
        }
    }

    /**
     * @brief 遍历路径指令序列，生成展平边与隐式闭合边并返回紧致包围盒。
     *
     * @param path 路径元素序列。
     * @param tolerance 曲线展平容差。
     * @return 路径的精确轴对齐包围盒；若路径不含任何绘制段则返回零矩形。
     * @throws ResourceError.limitExceeded 当路径元素数或曲线细分工作量超限时抛出。
     * @throws GraphicsValueError.outOfRange 当绘制指令前缺少 `.move` 起点或尺寸非法时抛出。
     * @throws GraphicsValueError.nonFinite 当坐标或包围盒尺寸非有限时抛出。
     */
    mutating func build(_ path: [PathElement2D], tolerance: Double?, transform: Affine2D? = nil) throws -> Rect2D {
        guard path.count <= work else { throw ResourceError.limitExceeded }
        work -= path.count
        var first: Point2D?, current: Point2D?
        func map(_ point: Point2D) -> Point2D {
            guard let t = transform else { return point }
            return Point2D(x: t.a * point.x + t.c * point.y + t.tx,
                           y: t.b * point.x + t.d * point.y + t.ty)
        }
        func closeFill() {
            if tolerance != nil, let current, let first, current != first {
                closures.append(Edge(from: current, to: first, start: 0, end: 0))
            }
        }
        for element in path {
            if case let .move(point) = element {
                closeFill()
                let p = map(point)
                try p.validate()
                first = p
                current = p
                continue
            }
            guard let start = current, let first else { throw GraphicsValueError.outOfRange }
            let end: Point2D
            switch element {
            case .move: continue
            case .close:
                end = first
                // Relative SVG curves can return to the start within a few ulps.
                // Keep the fill edge even if its length cannot advance the arc table.
                if tolerance != nil {
                    if start != first, try length + start.distance(first) == length {
                        closeFill()
                    } else {
                        try append(start, end)
                    }
                }
            case let .line(p):
                end = map(p)
                if tolerance != nil { try append(start, end) }
            case let .quad(c, p):
                end = map(p)
                try curve([start, map(c), end], tolerance: tolerance)
            case let .cubic(c, d, p):
                end = map(p)
                try curve([start, map(c), map(d), end], tolerance: tolerance)
            }
            try include(start)
            try include(end)
            current = end
        }
        closeFill()
        if !low.x.isFinite {
            return Rect2D(origin: Point2D(x: 0, y: 0), size: Size2D(width: 0, height: 0))
        }
        let size = Size2D(width: high.x - low.x, height: high.y - low.y)
        try size.validate()
        return Rect2D(origin: low, size: size)
    }
}

/**
 * @brief 不可变二维路径度量对象，提供精确包围盒、总弧长、沿路径采样、点包含判定及描边边界估算。
 */
public struct PathMeasure: Sendable {
    /// @brief 路径的精确轴对齐包围盒。
    public let bounds: Rect2D
    /// @brief 路径展平后的总弧长。
    public let length: Double
    /// @brief 分别表示用于采样与命中的显式展平边列表 `edges` 和开放子路径隐式闭合边列表 `closures`。
    private let edges, closures: [Edge]

    /**
     * @brief 使用路径元素数组和展平容差构造路径度量对象。
     *
     * @param path 待度量的二维路径指令序列。
     * @param tolerance 曲线展平允许的最大几何误差，必须有限且大于 `0`。
     * @throws GraphicsValueError 当容差无效、路径缺少起点或几何计算溢出时抛出。
     * @throws ResourceError.limitExceeded 当路径过于复杂或细分次数超过配额时抛出。
     */
    public init(_ path: [PathElement2D], tolerance: Double) throws {
        try requireFinite(tolerance)
        guard tolerance > 0 else { throw GraphicsValueError.outOfRange }
        var builder = PathBuilder()
        bounds = try builder.build(path, tolerance: tolerance)
        length = builder.length
        edges = builder.edges
        closures = builder.closures
    }

    /// Evaluate the curve extrema in the destination space without flattening.
    @_spi(Rendering) public static func bounds(of path: [PathElement2D],
                                               transformedBy transform: Affine2D) throws -> Rect2D {
        var builder = PathBuilder()
        return try builder.build(path, tolerance: nil, transform: transform.checked())
    }

    /**
     * @brief 沿展平后的折线按弧长采样位置和单位切向量。恰好落在分段交界时使用后一段，路径终点使用最后一段。
     *
     * @param distance 沿路径的弧长偏移，必须有限且位于 `[0, length]` 区间内。
     * @return 包含采样点位置 `point` 与对应单位方向切向量 `tangent` 的元组。
     * @throws GraphicsValueError.nonFinite 当 `distance` 或边长计算结果为非有限值时抛出。
     * @throws GraphicsValueError.outOfRange 当路径无有效边或 `distance` 超出 `[0, length]` 时抛出。
     */
    public func sample(distance: Double) throws -> (point: Point2D, tangent: Point2D) {
        try requireFinite(distance)
        guard !edges.isEmpty, (0...length).contains(distance) else { throw GraphicsValueError.outOfRange }
        var lo = 0, hi = edges.count - 1
        while lo < hi {
            let i = (lo + hi) / 2
            if edges[i].end <= distance { lo = i + 1 } else { hi = i }
        }
        let edge = edges[lo]
        let span = try edge.from.distance(edge.to)
        let t = (distance - edge.start) / (edge.end - edge.start)
        return (distance == length ? edge.to : edge.from.mix(edge.to, t),
                Point2D(x: (edge.to.x - edge.from.x) / span, y: (edge.to.y - edge.from.y) / span))
    }

    /**
     * @brief 按给定填充规则检查点是否在展平后的路径内部或边界上。开放子路径在此检查中按闭合处理。
     *
     * @param point 待检测的二维点；若坐标非有限则直接返回 `false`。
     * @param rule 填充判定规则（非零环绕或奇偶规则）。
     * @return 若点落在路径边界上或按规则位于填充区域内部则返回 `true`，否则返回 `false`。
     */
    public func contains(_ point: Point2D, rule: FillRule) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        var winding = 0
        for group in [edges, closures] {
            for edge in group {
                let a = edge.from, b = edge.to
                if point.y < min(a.y, b.y) || point.y > max(a.y, b.y) { continue }
                if a.y == b.y {
                    if (min(a.x, b.x)...max(a.x, b.x)).contains(point.x) { return true }
                    continue
                }
                let x = point.y == b.y ? b.x : a.x + (b.x - a.x) * ((point.y - a.y) / (b.y - a.y))
                if x == point.x { return true }
                if x > point.x && point.y < max(a.y, b.y) { winding += b.y > a.y ? 1 : -1 }
            }
        }
        return rule == .evenOdd ? !winding.isMultiple(of: 2) : winding != 0
    }

    /**
     * @brief 根据描边样式的线宽、线帽和尖角限制保守估算路径描边后的外扩包围盒。
     *
     * @param style 描边样式配置。
     * @return 保证覆盖描边几何的轴对齐包围盒。
     * @throws GraphicsValueError.nonFinite 当外扩后的边界坐标或尺寸溢出为非有限值时抛出。
     */
    public func strokeBounds(_ style: StrokeStyle) throws -> Rect2D {
        let cap = style.startCap == .square || style.endCap == .square ? 2.0.squareRoot() : 1
        let factor = style.join == .miter ? max(cap, style.miterLimit) : cap
        let pad = style.width * 0.5 * factor
        let origin = Point2D(x: bounds.origin.x - pad, y: bounds.origin.y - pad)
        let size = Size2D(width: bounds.size.width + 2 * pad, height: bounds.size.height + 2 * pad)
        try requireFinite(origin.x, origin.y, size.width, size.height, origin.x + size.width, origin.y + size.height)
        return Rect2D(origin: origin, size: size)
    }
}

extension PathMeasure {
    /// Inline intervals whose entire cross-axis strip lies inside the flattened
    /// fill. Sweep the middle scanline, excluding the projected boundary of the
    /// open strip so a small hole between the two outer scanlines is not missed.
    package func interiorIntervals(across band: Range<Double>, vertical: Bool,
                                   rule: FillRule) throws -> [Range<Double>] {
        struct Event {
            let position: Double
            let winding, obstruction: Int
        }
        var events: [Event] = []
        let middle = band.lowerBound + (band.upperBound - band.lowerBound) / 2
        for group in [edges, closures] {
            for edge in group {
                let a = vertical ? edge.from.x : edge.from.y
                let b = vertical ? edge.to.x : edge.to.y
                if max(a, b) <= band.lowerBound || min(a, b) >= band.upperBound { continue }
                let x = vertical ? edge.from.y : edge.from.x
                let y = vertical ? edge.to.y : edge.to.x
                func project(_ v: Double) -> Double {
                    if v == a { return x }
                    if v == b { return y }
                    return x + (y - x) * ((v - a) / (b - a))
                }
                if (a <= middle && middle < b) || (b <= middle && middle < a) {
                    events.append(Event(position: project(middle), winding: a < b ? 1 : -1, obstruction: 0))
                }
                let p = a == b ? x : project(max(band.lowerBound, min(a, b)))
                let q = a == b ? y : project(min(band.upperBound, max(a, b)))
                if p != q {
                    events.append(Event(position: min(p, q), winding: 0, obstruction: 1))
                    events.append(Event(position: max(p, q), winding: 0, obstruction: -1))
                }
            }
        }
        try Task.checkCancellation()
        events.sort { $0.position < $1.position }
        var intervals: [Range<Double>] = []
        var winding = 0, blocked = 0
        var previous = events.first?.position ?? 0
        for event in events {
            let inside = rule == .evenOdd ? winding % 2 != 0 : winding != 0
            if previous < event.position, inside, blocked == 0 {
                if let last = intervals.last, last.upperBound == previous {
                    intervals[intervals.count - 1] = last.lowerBound..<event.position
                } else {
                    intervals.append(previous..<event.position)
                }
            }
            winding += event.winding
            blocked += event.obstruction
            previous = event.position
        }
        return intervals
    }
}

extension PathMeasure {
    // Unlike fill measurement, stroke expansion must preserve open ends and
    // directionless segments. Reuse the adaptive curve subdivision only.
    struct StrokeEnds {
        var incoming = [Int: StrokeEndpoint]()
        var outgoing = [Int: StrokeEndpoint]()
    }

    /// Preserve contour boundaries and explicit closes when replacing curves by chords.
    @_spi(Rendering) public static func flattened(_ path: [PathElement2D], tolerance: Double) throws -> [PathElement2D] {
        guard tolerance.isFinite, tolerance > 0 else { throw GraphicsValueError.outOfRange }
        var result = [PathElement2D]()
        try strokeContours(path, tolerance: tolerance) { points, closed, _ in
            guard let first = points.first else { return }
            result.append(.move(first))
            for point in points.dropFirst().dropLast(closed ? 1 : 0) { result.append(.line(point)) }
            if closed { result.append(.close) }
        }
        return result
    }

    static func strokeContours(_ path: [PathElement2D], radius: Double = 0, tolerance: Double = 0.025,
                               visit: ([Point2D], Bool, StrokeEnds) throws -> Void) throws {
        var ends = StrokeEnds()
        var points = [Point2D]()
        var count = 0
        for item in path {
            if case .move(let p) = item {
                if points.count > 1 { try visit(points, false, ends) }
                ends = StrokeEnds()
                points = [p]
                continue
            }
            guard let p = points.last else { throw GraphicsValueError.outOfRange }
            var builder = PathBuilder()
            let index = points.count - 1
            // The final chord cannot reconstruct the tangent or the signed
            // radius needed by SVG arcs joins. Keep the original derivatives.
            func record(_ a: Point2D, _ b: Point2D?, _ q: Point2D) {
                guard radius > 0 else { return }
                func xy(_ v: Point2D) -> SIMD2<Double> { .init(v.x, v.y) }
                let factor = b == nil ? 0.5 : 2.0 / 3
                ends.outgoing[index] = StrokeEndpoint(from: xy(p), through: xy(a), then: xy(b ?? q),
                    last: xy(q), factor: factor, scale: radius, outgoing: true)
                ends.incoming[points.count - 1] = StrokeEndpoint(from: xy(q), through: xy(b ?? a),
                    then: xy(b == nil ? p : a), last: xy(p), factor: factor, scale: radius, outgoing: false)
            }
            switch item {
            case .move: break
            case .line(let q): points.append(q)
            case .quad(let a, let q):
                try builder.flatten([p, a, q], tolerance: tolerance, depth: 0)
                points.append(contentsOf: builder.edges.map(\.to))
                if builder.edges.isEmpty { points.append(q) }
                record(a, nil, q)
            case .cubic(let a, let b, let q):
                try builder.flatten([p, a, b, q], tolerance: tolerance, depth: 0)
                points.append(contentsOf: builder.edges.map(\.to))
                if builder.edges.isEmpty { points.append(q) }
                record(a, b, q)
            case .close:
                if let start = points.first, points.count > 1 {
                    if start != p { points.append(start) }
                    try visit(points, true, ends)
                    ends = StrokeEnds()
                    points = [start]
                }
            }
            count += max(1, builder.edges.count)
            guard count <= 500_000 else { throw ResourceError.limitExceeded }
        }
        if points.count > 1 { try visit(points, false, ends) }
    }
}
