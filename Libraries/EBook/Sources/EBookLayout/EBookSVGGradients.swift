import struct GraphicsCore.RGBColor
import struct GraphicsCore.Point2D
import struct GraphicsCore.Size2D
import struct GraphicsCore.Rect2D
import struct GraphicsCore.Affine2D
/**
 * @file EBookSVGGradients.swift
 * @brief 解析阅读文档及打包 SVG 资源中的线性与径向渐变绘制服务器，生成 Core Graphics 渐变着色与相切径向光栅回退绘制。
 */

import PublicationCore
import EBookStyles
import CoreGraphics
import Foundation

/**
 * @brief SVG 渐变（`<linearGradient>` 与 `<radialGradient>`）绘制服务器解析器。
 *
 * 从阅读文档及其打包的外部 SVG 资源中解析渐变定义、模板继承链与色标列表。
 * 渐变坐标始终保留在渐变自身坐标系中，直到 Core Graphics 在应用路径变换后统一绘制。
 */
final class EBookSVGGradients {
    /// @brief 矢量绘制源类型别名。
    typealias Paint = EBookFixedPage.Vector.Paint.Source
    /// @brief 受支持的渐变元素名称集合（小写）。
    static let elementNames: Set<String> = ["lineargradient", "radialgradient"]

    /**
     * @brief SVG 渐变超出 `[0, 1]` 范围时的扩散方式（`spreadMethod`）。
     */
    fileprivate enum Spread: String {
        /// @brief 使用起止端点色标填充外部区域（`pad`）。
        case pad
        /// @brief 周期性重复渐变色带（`repeat`）。
        case repeatColors = "repeat"
        /// @brief 镜像往返反射渐变色带（`reflect`）。
        case reflect
    }

    /**
     * @brief 单个规范化后的渐变色标。
     */
    fileprivate struct Stop {
        /// @brief 单调递增的色标位置，范围限定在 `0...1`。
        let position: Double
        /// @brief 目标色彩空间下的 RGBA 四分量颜色值（未预乘）。
        let components: SIMD4<Double>
    }

    /**
     * @brief 沿 `href` 模板链合并完成后的完整渐变定义。
     */
    private struct Definition {
        /// @brief 是否为径向渐变（`true` 表示 `<radialGradient>`，`false` 表示 `<linearGradient>`）。
        let radial: Bool
        /// @brief 继承合并后的几何与变换属性字典。
        let attributes: [String: String]
        /// @brief 渐变插值所使用的色彩空间（sRGB 或线性 sRGB）。
        let space: CGColorSpace
        /// @brief 解析并转换到 `space` 的色标序列。
        let stops: [Stop]
        /// @brief 渐变变换等特性是否受当前渲染管线支持。
        let supported: Bool

        /// @brief 指示渐变是否采用 `userSpaceOnUse` 坐标单位。
        var userSpace: Bool { attributes["gradientUnits"] == "userSpaceOnUse" }
        /// @brief 渐变的扩散模式，默认回退为 `.pad`。
        var spread: Spread { attributes["spreadMethod"].flatMap(Spread.init(rawValue:)) ?? .pad }

        /**
         * @brief 解析渐变坐标对（如 `x1/y1`、`x2/y2`、`cx/cy`）。
         *
         * @param x X 轴属性名。
         * @param y Y 轴属性名。
         * @param defaultX X 轴缺失时的默认值字符串。
         * @param defaultY Y 轴缺失时的默认值字符串。
         * @param size 百分比换算所相对的参考尺寸。
         * @return 求值后的二维坐标点。
         */
        func point(_ x: String, _ y: String, defaultX: String, defaultY: String, in size: Size2D) -> Point2D {
            Point2D(x: EBookFixedPage.length(attributes[x] ?? defaultX, relative: size.width) ?? 0,
                    y: EBookFixedPage.length(attributes[y] ?? defaultY, relative: size.height) ?? 0)
        }

        /**
         * @brief 计算径向渐变的焦点圆（`fx, fy, fr`）与外圆（`cx, cy, r`）几何参数。
         *
         * @param size 坐标与半径百分比换算所相对的参考尺寸。
         * @return 包含焦点坐标、焦点半径、圆心坐标及外圆半径的元组。
         */
        func circles(in size: Size2D) -> (focus: Point2D, focalRadius: Double, center: Point2D, radius: Double) {
            let center = point("cx", "cy", defaultX: "50%", defaultY: "50%", in: size)
            let focus = Point2D(x: EBookFixedPage.length(attributes["fx"], relative: size.width) ?? center.x,
                                y: EBookFixedPage.length(attributes["fy"], relative: size.height) ?? center.y)
            let diagonal = hypot(size.width, size.height) / sqrt(2)
            let radius = EBookFixedPage.length(attributes["r"], relative: diagonal) ?? diagonal / 2
            let focalRadius = EBookFixedPage.length(attributes["fr"], relative: diagonal) ?? 0
            return (focus, focalRadius, center, radius)
        }
    }

    /**
     * @brief 负责对渐变色标进行区间映射、扩散折叠与颜色插值的采样函数对象。
     */
    fileprivate final class Ramp {
        /// @brief 已排序的渐变色标数组。
        let stops: [Stop]
        /// @brief 将 `CGFunction` 的 `[0, 1]` 定义域映射到的实际参数区间。
        let interval: ClosedRange<Double>
        /// @brief 渐变扩散方式。
        let spread: Spread
        /// @brief 额外叠加到输出透明度的整体不透明度。
        let opacity: Double

        /**
         * @brief 创建一个渐变色带采样器。
         *
         * @param stops 色标列表。
         * @param interval 参数映射闭区间。
         * @param spread 扩散方式。
         * @param opacity 整体不透明度。
         */
        init(stops: [Stop], interval: ClosedRange<Double>, spread: Spread, opacity: Double) {
            self.stops = stops
            self.interval = interval
            self.spread = spread
            self.opacity = opacity
        }

        /**
         * @brief 构造供 `CGShading` 使用的一维到四维（RGBA）`CGFunction` 回调对象。
         *
         * @return 构造成功的 `CGFunction`；失败时返回 `nil`。
         */
        func function() -> CGFunction? {
            let info = Unmanaged.passRetained(self).toOpaque()
            var callbacks = CGFunctionCallbacks(version: 0, evaluate: { info, input, output in
                let ramp = Unmanaged<Ramp>.fromOpaque(info!).takeUnretainedValue()
                let position = ramp.interval.lowerBound + input[0] * (ramp.interval.upperBound - ramp.interval.lowerBound)
                let sample = ramp.color(at: position)
                for component in 0..<4 { output[component] = Double(sample[component]) }
            }, releaseInfo: { info in
                Unmanaged<Ramp>.fromOpaque(info!).release()
            })
            guard let function = CGFunction(info: info, domainDimension: 1, domain: [0, 1], rangeDimension: 4,
                                            range: [0, 1, 0, 1, 0, 1, 0, 1], callbacks: &callbacks) else {
                Unmanaged<Ramp>.fromOpaque(info).release()
                return nil
            }
            return function
        }

        /**
         * @brief 计算指定偏移位置处的渐变插值颜色。
         *
         * @param offset 原始渐变参数偏移量。
         * @return 应用扩散模式、色标插值与整体不透明度后的 RGBA 向量。
         */
        func color(at offset: Double) -> SIMD4<Double> {
            var position = offset
            switch spread {
            case .pad: position = min(1, max(0, position))
            case .repeatColors: position -= floor(position)
            case .reflect:
                position -= 2 * floor(position / 2)
                if position > 1 { position = 2 - position }
            }
            var first = 0
            var last = stops.count
            while first < last {
                let middle = (first + last) / 2
                if stops[middle].position <= position { first = middle + 1 }
                else { last = middle }
            }
            let left = stops[max(0, first - 1)]
            let right = stops[min(first, stops.count - 1)]
            let fraction = left.position == right.position ? 0 : Double((position - left.position) / (right.position - left.position))
            var color = left.components + fraction * (right.components - left.components)
            color.w *= Double(opacity)
            return color
        }

        /// @brief 色带在 `[0, 1]` 区间上的积分平均颜色，用于高频相切区域的极限收敛填充。
        var average: SIMD4<Double> {
            var color = Double(stops[0].position) * stops[0].components
            for (left, right) in zip(stops, stops.dropFirst()) {
                let weight = Double(right.position - left.position) / 2
                color += (left.components + right.components) * weight
            }
            let last = stops[stops.count - 1]
            color += Double(1 - last.position) * last.components
            color.w *= Double(opacity)
            return color
        }
    }

    /**
     * @brief 焦点圆与外圆内切的重复/反射径向渐变光栅绘制器。
     *
     * 当径向渐变的半径扩张速率恰好等于圆心漂移距离且扩散模式非 `.pad` 时，
     * `CGShading` 无法解析相切奇点附近无穷循环的同切圆族，因此由该类型逐像素解析并渲染为位图。
     */
    struct TangentRadial {
        /// @brief 所有同切圆族的公共切点（顶点）。
        let apex: Point2D
        /// @brief 从焦点指向外圆圆心的单位轴向量。
        let axis: Point2D
        /// @brief 单位参数变化对应的半径扩张量（`r - fr`）。
        let expansion: Double
        /// @brief 切点处对应的渐变参数偏移（`-fr / expansion`）。
        let apexOffset: Double
        /// @brief 从渐变局部空间映射到目标绘制坐标系的仿射变换。
        let transform: Affine2D
        /// @brief 渲染位图所使用的色彩空间。
        let space: CGColorSpace
        /// @brief 用于逐像素颜色采样的色带对象。
        fileprivate let ramp: Ramp

        /**
         * @brief 在当前裁切区域内逐像素光栅化相切径向渐变并绘制到图形上下文。
         *
         * @param context 目标 Core Graphics 绘制上下文。
         * @param pixelLimit 可选的最大离屏光栅像素预算；未指定时默认上限为 1,048,576 像素。
         */
        func draw(in context: CGContext, pixelLimit: Int?) {
            let bounds = context.bookClip
            let device = context.bookDevice
            let width = bounds.width * hypot(device.a, device.b)
            let height = bounds.height * hypot(device.c, device.d)
            let limit = Double(max(1, min(pixelLimit ?? 1_048_576, 1_048_576)))
            guard width.isFinite, height.isFinite, width > 0, height > 0 else { return }
            let dimension = min(2048, limit)
            let reduction = min(1, dimension / width, dimension / height, sqrt(limit / width / height))
            let columns = max(1, Int((width * reduction).rounded(.down)))
            let rows = max(1, Int((height * reduction).rounded(.down)))
            guard let raster = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                            CGBitmapInfo.byteOrder32Big.rawValue),
                  let bytes = raster.data?.assumingMemoryBound(to: UInt8.self) else { return }

            let inverse = transform.inverted()
            let dx = bounds.width / Double(columns), dy = bounds.height / Double(rows)
            let stepX = Point2D(x: inverse.a * dx, y: inverse.b * dx)
            let stepY = Point2D(x: inverse.c * dy, y: inverse.d * dy)
            let average = ramp.average
            let period: Double = ramp.spread == .reflect ? 2 : 1
            func byte(_ value: Double) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }

            for row in 0..<rows {
                let start = Point2D(x: bounds.minX + dx / 2, y: bounds.minY + (Double(row) + 0.5) * dy).applying(inverse)
                for column in 0..<columns {
                    let x = start.x - apex.x + Double(column) * stepX.x
                    let y = start.y - apex.y + Double(column) * stepX.y
                    let advance = x * axis.x + y * axis.y
                    var color = average
                    if advance > 0 {
                        // The circles touch at a common apex and have radius equal to their distance from it.
                        let radius = (x * x + y * y) / (2 * advance)
                        let offset = apexOffset + radius / expansion
                        let derivative = Point2D(x: (x - radius * axis.x) / (expansion * advance),
                                                 y: (y - radius * axis.y) / (expansion * advance))
                        let pixelSpan = abs(derivative.x * stepX.x + derivative.y * stepX.y)
                            + abs(derivative.x * stepY.x + derivative.y * stepY.y)
                        // Close to the tangent, an unresolved cycle converges to the same average color.
                        if offset.isFinite, pixelSpan < period { color = ramp.color(at: offset) }
                    }
                    let pixel = bytes + row * raster.bytesPerRow + column * 4
                    pixel[0] = byte(color.x * color.w)
                    pixel[1] = byte(color.y * color.w)
                    pixel[2] = byte(color.z * color.w)
                    pixel[3] = byte(color.w)
                }
            }
            guard let image = raster.makeImage() else { return }
            context.translateBy(x: bounds.minX, y: bounds.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: Rect2D(origin: .zero, size: bounds.size))
        }
    }

    /**
     * @brief 渐变解析所需的文档级作用域。
     */
    private struct Scope {
        /// @brief 文档对应的章节结构。
        let chapter: EBookChapter
        /// @brief 文档对应的样式表。
        let css: EBookCSS
        /// @brief 元素路径到直接子节点数组的映射。
        let children: [[Int]: [EBookChapter.Element]]
    }

    /// @brief 当前阅读页面的作用域。
    private let page: Scope
    /// @brief 可选的外部 SVG 资源加载器。
    private let resources: EBookSVGResources?
    /// @brief 按引用缓存的已解析渐变定义字典。
    private var definitions: [EBookReference: Definition] = [:]

    /**
     * @brief 初始化 SVG 渐变解析器。
     *
     * @param chapter 当前章节文档。
     * @param css 当前章节样式表。
     * @param children 章节元素子节点索引表。
     * @param resources 可选的外部 SVG 资源加载器。
     */
    init(chapter: EBookChapter, css: EBookCSS, children: [[Int]: [EBookChapter.Element]],
         resources: EBookSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    /**
     * @brief 检查给定的绘制属性值中引用的渐变是否受当前渲染管线支持。
     *
     * @param source `fill` 或 `stroke` 等绘制属性值。
     * @return 若不含 URL 引用、未找到渐变定义或渐变定义受支持则返回 `true`；否则返回 `false`。
     */
    func supportsPaint(_ source: String?) -> Bool {
        guard let source, let address = EBookCSS.address(in: source[...]) else { return true }
        return definition(for: address.url)?.supported ?? true
    }

    /**
     * @brief 为目标图形解析指定 URL 对应的渐变绘制源。
     *
     * @param address 渐变元素的引用 URL。
     * @param bounds 目标图形的对象边界盒（`objectBoundingBox`）。
     * @param paintBounds 实际需要填充或描边的边界矩形，用于计算非 `pad` 扩散模式的参数扩展范围。
     * @param viewport 当前 SVG 视口尺寸。
     * @param opacity 叠加到渐变上的绘制不透明度。
     * @param transform 目标图形坐标系到页面绘制坐标系的仿射变换。
     * @return 解析生成的 `Paint`（纯色、空绘制、相切径向光栅或 `CGShading`）；引用无效或不受支持时返回 `nil`。
     */
    func paint(for address: String, bounds: Rect2D, paintBounds: Rect2D, viewport: Size2D, opacity: Double,
               transform: Affine2D) -> Paint? {
        guard let definition = definition(for: address), definition.supported else { return nil }
        let attributes = definition.attributes
        let userSpace = definition.userSpace
        guard userSpace || (bounds.width > 0 && bounds.height > 0) else { return .empty }
        guard let last = definition.stops.last else { return .empty }
        func lastColor() -> Paint {
            var components = last.components
            components.w *= Double(opacity)
            return RGBColor(components, in: definition.space.name == CGColorSpace.linearSRGB ? .linearSRGB : .sRGB)
                .map(Paint.color) ?? .empty
        }
        if definition.stops.count == 1 { return lastColor() }
        let coordinateSize = userSpace ? viewport : Size2D(width: 1, height: 1)
        let units = userSpace ? Affine2D.identity
            : Affine2D(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
        let localMap = (attributes["gradientTransform"].flatMap(EBookFixedPage.affine) ?? .identity).concatenating(units)
        let determinant = localMap.a * localMap.d - localMap.b * localMap.c
        guard determinant.isFinite, determinant != 0 else { return .empty }
        let localBounds = paintBounds.applying(localMap.inverted())
        let corners = [Point2D(x: localBounds.minX, y: localBounds.minY), Point2D(x: localBounds.maxX, y: localBounds.minY),
                       Point2D(x: localBounds.minX, y: localBounds.maxY), Point2D(x: localBounds.maxX, y: localBounds.maxY)]
        let spread = definition.spread
        func interpolate(_ start: Point2D, _ end: Point2D, at fraction: Double) -> CGPoint {
            CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
        }
        func function(_ interval: ClosedRange<Double>) -> CGFunction? {
            Ramp(stops: definition.stops, interval: interval, spread: spread, opacity: opacity).function()
        }
        let extends = spread == .pad
        let shading: CGShading?
        if definition.radial {
            let (focus, focalRadius, center, radius) = definition.circles(in: coordinateSize)
            guard radius >= 0, focalRadius >= 0 else { return nil }
            if radius == 0 { return lastColor() }
            if center == focus && radius == focalRadius { return .empty }
            var interval: ClosedRange<Double> = 0...1
            if !extends {
                let expansion = radius - focalRadius
                let drift = hypot(center.x - focus.x, center.y - focus.y)
                if expansion <= -drift { return .empty }
                if expansion > 0, drift > 0, abs(expansion - drift) <= max(expansion, drift).ulp * 8 {
                    let axis = Point2D(x: (center.x - focus.x) / drift, y: (center.y - focus.y) / drift)
                    let apex = Point2D(x: focus.x - focalRadius * axis.x, y: focus.y - focalRadius * axis.y)
                    return .tangentRadial(.init(apex: apex, axis: axis, expansion: expansion, apexOffset: -focalRadius / expansion,
                                                transform: localMap.concatenating(transform), space: definition.space,
                                                ramp: Ramp(stops: definition.stops, interval: 0...1, spread: spread, opacity: opacity)))
                }
                let distance = corners.map { hypot($0.x - focus.x, $0.y - focus.y) }.max() ?? 0
                if expansion > drift {
                    let lower = -focalRadius / expansion
                    let upper = max(1, (distance - focalRadius) / (expansion - drift))
                    guard lower.isFinite, upper.isFinite else { return nil }
                    interval = lower...upper
                } else {
                    guard drift > abs(expansion) else { return nil }
                    // For a point on circle t, the reverse triangle inequality gives
                    // |t| * (drift - |expansion|) <= distance + focalRadius.
                    // Extend in both directions, but stop any contracting circle at radius zero.
                    let bound = max(1, (distance + focalRadius) / (drift - abs(expansion)))
                    let lower = expansion > 0 ? max(-bound, -focalRadius / expansion) : -bound
                    let upper = expansion < 0 ? min(bound, -focalRadius / expansion) : bound
                    guard lower.isFinite, upper.isFinite else { return nil }
                    interval = lower...upper
                }
            }
            guard let function = function(interval) else { return nil }
            shading = CGShading(radialSpace: definition.space, start: interpolate(focus, center, at: interval.lowerBound),
                                startRadius: max(0, focalRadius + (radius - focalRadius) * interval.lowerBound),
                                end: interpolate(focus, center, at: interval.upperBound),
                                endRadius: max(0, focalRadius + (radius - focalRadius) * interval.upperBound),
                                function: function, extendStart: extends, extendEnd: extends)
        } else {
            let start = definition.point("x1", "y1", defaultX: "0%", defaultY: "0%", in: coordinateSize)
            let end = definition.point("x2", "y2", defaultX: "100%", defaultY: "0%", in: coordinateSize)
            let axis = Point2D(x: end.x - start.x, y: end.y - start.y)
            let squaredLength = axis.x * axis.x + axis.y * axis.y
            if squaredLength == 0 { return lastColor() }
            var interval: ClosedRange<Double> = 0...1
            if !extends {
                let parameters = corners.map { (($0.x - start.x) * axis.x + ($0.y - start.y) * axis.y) / squaredLength }
                guard parameters.allSatisfy(\.isFinite) else { return nil }
                interval = min(0, parameters.min() ?? 0)...max(1, parameters.max() ?? 1)
            }
            guard let function = function(interval) else { return nil }
            shading = CGShading(axialSpace: definition.space, start: interpolate(start, end, at: interval.lowerBound),
                                end: interpolate(start, end, at: interval.upperBound), function: function,
                                extendStart: extends, extendEnd: extends)
        }
        return shading.map { .shading($0, localMap.concatenating(transform)) }
    }

    /**
     * @brief 获取引用目标所属的文档作用域。
     *
     * @param reference 目标资源引用。
     * @return 当前页面作用域或已加载外部 SVG 文档的作用域；加载失败返回 `nil`。
     */
    private func scope(for reference: EBookReference) -> Scope? {
        if reference.path == page.chapter.reference.path { return page }
        guard let document = try? resources?.document(for: reference) else { return nil }
        return Scope(chapter: document.chapter, css: document.stylesheet, children: document.children)
    }

    /**
     * @brief 解析并缓存指定地址对应的渐变定义，并沿 `href` 链继承模板属性与色标。
     *
     * @param address 渐变元素的 URL 地址。
     * @return 解析后的渐变定义；地址无效、未指向渐变元素或任务已取消时返回 `nil`。
     */
    private func definition(for address: String) -> Definition? {
        guard let reference = EBookReference(href: address, from: page.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        if let cached = definitions[reference] { return cached }
        guard let rootScope = scope(for: reference), let root = rootScope.chapter.element(withFragment: fragment),
              isGradient(root) else { return nil }
        let coordinates = root.name == "radialgradient" ? ["cx", "cy", "fx", "fy", "r", "fr"] : ["x1", "y1", "x2", "y2"]
        var attributes: [String: String] = [:]
        var stops: [EBookChapter.Element] = []
        var stopScope = rootScope.css
        var clonesStops = false
        var visited: Set<EBookReference> = []
        var current = reference
        var scope = rootScope
        var element = root
        while visited.insert(current).inserted {
            if Task.isCancelled { return nil }
            let geometry = ["gradientUnits", "gradientTransform", "spreadMethod"] + (element.name == root.name ? coordinates : [])
            let style = scope.css.declarations(for: element)
            for key in geometry where attributes[key] == nil {
                attributes[key] = (key == "gradientTransform" ? style["transform"] : nil)
                    ?? element.attributes[key] ?? element.attributes[key.lowercased()]
            }
            if stops.isEmpty {
                stops = scope.children[element.path, default: []].filter { $0.name == "stop" && $0.namespace == EBookMarkup.svgNamespace }
                stopScope = scope.css
                clonesStops = current != reference
            }
            guard let href = element.attributes["href"], let next = EBookReference(href: href, from: current.path),
                  let target = next.fragment else { break }
            if next.path != current.path {
                // External SVG is parsed in secure static mode. Its templates can only reference that same document.
                guard current.path == page.chapter.reference.path, let external = self.scope(for: next) else { break }
                scope = external
            }
            guard let template = scope.chapter.element(withFragment: target), isGradient(template) else { break }
            current = next
            element = template
        }
        let inherited = colorStyle(at: root.path, in: rootScope)
        let linear = inherited["color-interpolation"]?.lowercased() == "linearrgb"
        let space = CGColorSpace(name: linear ? CGColorSpace.linearSRGB : CGColorSpace.sRGB)!
        var offset: Double = 0
        let colors = stops.map { stop -> Stop in
            let root = clonesStops ? stop.path : nil
            let style = stop.attributes.merging(stopScope.declarations(for: stop, instanceRoot: root)) { _, value in value }
            let color = if EBookCSSColor.isCurrent(style["stop-color"]) {
                style["color"].flatMap { $0 == "inherit" || EBookCSSColor.isCurrent($0) ? nil : $0 } ?? inherited["color"]
            } else { style["stop-color"] }
            let rgb = EBookCSSColor.resolve(color) ?? RGBColor(red: 0, green: 0, blue: 0, alpha: 1)
            let alpha = EBookFixedPage.svgOpacity(style["stop-opacity"], inheriting: 1) ?? 1
            let position = EBookFixedPage.length(stop.attributes["offset"], relative: 1) ?? 0
            offset = max(offset, min(1, position))
            var components = rgb.converted(to: linear ? .linearSRGB : .sRGB)?.channels ?? [0, 0, 0, 1]
            components[3] *= alpha
            return Stop(position: offset, components: SIMD4(Double(components[0]), Double(components[1]),
                                                              Double(components[2]), Double(components[3])))
        }
        let supported = attributes["gradientTransform"].map { $0 == "none" || EBookFixedPage.affine($0) != nil } ?? true
        let definition = Definition(radial: root.name == "radialgradient", attributes: attributes, space: space, stops: colors,
                                    supported: supported)
        definitions[reference] = definition
        return definition
    }

    /**
     * @brief 沿祖先链解析渐变根元素继承的 `color` 与 `color-interpolation` 样式属性。
     *
     * @param path 渐变根元素在章节树中的路径。
     * @param scope 渐变元素所属作用域。
     * @return 包含已解析 `color` 和/或 `color-interpolation` 的属性字典。
     */
    private func colorStyle(at path: [Int], in scope: Scope) -> [String: String] {
        var values: [String: String] = [:]
        var path = path
        while let element = scope.chapter.element(at: path) {
            let style = scope.css.declarations(for: element)
            for key in ["color", "color-interpolation"] where values[key] == nil {
                if let value = style[key] ?? element.attributes[key], value != "inherit", !EBookCSSColor.isCurrent(value) {
                    values[key] = value
                }
            }
            if path.isEmpty || values.count == 2 { break }
            path.removeLast()
        }
        return values
    }

    /**
     * @brief 判断元素是否为受支持的 SVG 渐变元素。
     *
     * @param element 待判断的章节元素。
     * @return 属于 SVG 命名空间且名称在 `elementNames` 中时返回 `true`。
     */
    private func isGradient(_ element: EBookChapter.Element) -> Bool {
        element.namespace == EBookMarkup.svgNamespace && Self.elementNames.contains(element.name)
    }
}
