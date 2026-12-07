import CoreGraphics
import Foundation

/// Resolves paint servers from the reading document and its packaged SVG resources. Gradient coordinates stay
/// in their own space until Core Graphics draws through the transformed path.
final class ReaderEPUBSVGGradients {
    typealias Paint = ReaderEPUBFixedPage.Vector.Paint.Source
    static let elementNames: Set<String> = ["lineargradient", "radialgradient"]

    fileprivate enum Spread: String {
        case pad, repeatColors = "repeat", reflect
    }

    fileprivate struct Stop {
        let position: CGFloat
        let components: SIMD4<Double>
    }

    private struct Definition {
        let radial: Bool
        let attributes: [String: String]
        let space: CGColorSpace
        let stops: [Stop]
        let supported: Bool

        var userSpace: Bool { attributes["gradientUnits"] == "userSpaceOnUse" }
        var spread: Spread { attributes["spreadMethod"].flatMap(Spread.init(rawValue:)) ?? .pad }

        func point(_ x: String, _ y: String, defaultX: String, defaultY: String, in size: CGSize) -> CGPoint {
            CGPoint(x: ReaderEPUBFixedPage.length(attributes[x] ?? defaultX, relative: size.width) ?? 0,
                    y: ReaderEPUBFixedPage.length(attributes[y] ?? defaultY, relative: size.height) ?? 0)
        }

        func circles(in size: CGSize) -> (focus: CGPoint, focalRadius: CGFloat, center: CGPoint, radius: CGFloat) {
            let center = point("cx", "cy", defaultX: "50%", defaultY: "50%", in: size)
            let focus = CGPoint(x: ReaderEPUBFixedPage.length(attributes["fx"], relative: size.width) ?? center.x,
                                y: ReaderEPUBFixedPage.length(attributes["fy"], relative: size.height) ?? center.y)
            let diagonal = hypot(size.width, size.height) / sqrt(2)
            let radius = ReaderEPUBFixedPage.length(attributes["r"], relative: diagonal) ?? diagonal / 2
            let focalRadius = ReaderEPUBFixedPage.length(attributes["fr"], relative: diagonal) ?? 0
            return (focus, focalRadius, center, radius)
        }
    }

    fileprivate final class Ramp {
        let stops: [Stop]
        let interval: ClosedRange<CGFloat>
        let spread: Spread
        let opacity: CGFloat

        init(stops: [Stop], interval: ClosedRange<CGFloat>, spread: Spread, opacity: CGFloat) {
            self.stops = stops
            self.interval = interval
            self.spread = spread
            self.opacity = opacity
        }

        func function() -> CGFunction? {
            let info = Unmanaged.passRetained(self).toOpaque()
            var callbacks = CGFunctionCallbacks(version: 0, evaluate: { info, input, output in
                let ramp = Unmanaged<Ramp>.fromOpaque(info!).takeUnretainedValue()
                let position = ramp.interval.lowerBound + input[0] * (ramp.interval.upperBound - ramp.interval.lowerBound)
                let sample = ramp.color(at: position)
                for component in 0..<4 { output[component] = CGFloat(sample[component]) }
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

        func color(at offset: CGFloat) -> SIMD4<Double> {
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

    struct TangentRadial {
        let apex: CGPoint
        let axis: CGPoint
        let expansion: CGFloat
        let apexOffset: CGFloat
        let transform: CGAffineTransform
        let space: CGColorSpace
        fileprivate let ramp: Ramp

        func draw(in context: CGContext, pixelLimit: Int?) {
            let bounds = context.boundingBoxOfClipPath
            let device = context.userSpaceToDeviceSpaceTransform
            let width = bounds.width * hypot(device.a, device.b)
            let height = bounds.height * hypot(device.c, device.d)
            let limit = CGFloat(max(1, min(pixelLimit ?? 1_048_576, 1_048_576)))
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
            let dx = bounds.width / CGFloat(columns), dy = bounds.height / CGFloat(rows)
            let stepX = CGPoint(x: inverse.a * dx, y: inverse.b * dx)
            let stepY = CGPoint(x: inverse.c * dy, y: inverse.d * dy)
            let average = ramp.average
            let period: CGFloat = ramp.spread == .reflect ? 2 : 1
            func byte(_ value: Double) -> UInt8 { UInt8((min(1, max(0, value)) * 255).rounded()) }

            for row in 0..<rows {
                let start = CGPoint(x: bounds.minX + dx / 2, y: bounds.minY + (CGFloat(row) + 0.5) * dy).applying(inverse)
                for column in 0..<columns {
                    let x = start.x - apex.x + CGFloat(column) * stepX.x
                    let y = start.y - apex.y + CGFloat(column) * stepX.y
                    let advance = x * axis.x + y * axis.y
                    var color = average
                    if advance > 0 {
                        // The circles touch at a common apex and have radius equal to their distance from it.
                        let radius = (x * x + y * y) / (2 * advance)
                        let offset = apexOffset + radius / expansion
                        let derivative = CGPoint(x: (x - radius * axis.x) / (expansion * advance),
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
            context.draw(image, in: CGRect(origin: .zero, size: bounds.size))
        }
    }

    private struct Scope {
        let chapter: ReaderEPUBChapter
        let css: ReaderEPUBCSS
        let children: [[Int]: [ReaderEPUBChapter.Element]]
    }

    private let page: Scope
    private let resources: ReaderEPUBSVGResources?
    private var definitions: [ReaderEPUBReference: Definition] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [ReaderEPUBChapter.Element]],
         resources: ReaderEPUBSVGResources?) {
        page = Scope(chapter: chapter, css: css, children: children)
        self.resources = resources
    }

    func supportsPaint(_ source: String?) -> Bool {
        guard let source, let address = ReaderEPUBCSS.address(in: source[...]) else { return true }
        return definition(for: address.url)?.supported ?? true
    }

    func paint(for address: String, bounds: CGRect, paintBounds: CGRect, viewport: CGSize, opacity: CGFloat,
               transform: CGAffineTransform) -> Paint? {
        guard let definition = definition(for: address), definition.supported else { return nil }
        let attributes = definition.attributes
        let userSpace = definition.userSpace
        guard userSpace || (bounds.width > 0 && bounds.height > 0) else { return .empty }
        guard let last = definition.stops.last else { return .empty }
        func lastColor() -> Paint {
            var components = last.components
            components.w *= Double(opacity)
            return CGColor(colorSpace: definition.space, components: components.indices.map { CGFloat(components[$0]) })
                .map(Paint.color) ?? .empty
        }
        if definition.stops.count == 1 { return lastColor() }
        let coordinateSize = userSpace ? viewport : CGSize(width: 1, height: 1)
        let units = userSpace ? CGAffineTransform.identity
            : CGAffineTransform(a: bounds.width, b: 0, c: 0, d: bounds.height, tx: bounds.minX, ty: bounds.minY)
        let localMap = (attributes["gradientTransform"].flatMap(ReaderEPUBFixedPage.affine) ?? .identity).concatenating(units)
        let determinant = localMap.a * localMap.d - localMap.b * localMap.c
        guard determinant.isFinite, determinant != 0 else { return .empty }
        let localBounds = paintBounds.applying(localMap.inverted())
        let corners = [CGPoint(x: localBounds.minX, y: localBounds.minY), CGPoint(x: localBounds.maxX, y: localBounds.minY),
                       CGPoint(x: localBounds.minX, y: localBounds.maxY), CGPoint(x: localBounds.maxX, y: localBounds.maxY)]
        let spread = definition.spread
        func interpolate(_ start: CGPoint, _ end: CGPoint, at fraction: CGFloat) -> CGPoint {
            CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
        }
        func function(_ interval: ClosedRange<CGFloat>) -> CGFunction? {
            Ramp(stops: definition.stops, interval: interval, spread: spread, opacity: opacity).function()
        }
        let extends = spread == .pad
        let shading: CGShading?
        if definition.radial {
            let (focus, focalRadius, center, radius) = definition.circles(in: coordinateSize)
            guard radius >= 0, focalRadius >= 0 else { return nil }
            if radius == 0 { return lastColor() }
            if center == focus && radius == focalRadius { return .empty }
            var interval: ClosedRange<CGFloat> = 0...1
            if !extends {
                let expansion = radius - focalRadius
                let drift = hypot(center.x - focus.x, center.y - focus.y)
                if expansion <= -drift { return .empty }
                if expansion > 0, drift > 0, abs(expansion - drift) <= max(expansion, drift).ulp * 8 {
                    let axis = CGPoint(x: (center.x - focus.x) / drift, y: (center.y - focus.y) / drift)
                    let apex = CGPoint(x: focus.x - focalRadius * axis.x, y: focus.y - focalRadius * axis.y)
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
            let axis = CGPoint(x: end.x - start.x, y: end.y - start.y)
            let squaredLength = axis.x * axis.x + axis.y * axis.y
            if squaredLength == 0 { return lastColor() }
            var interval: ClosedRange<CGFloat> = 0...1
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

    private func scope(for reference: ReaderEPUBReference) -> Scope? {
        if reference.path == page.chapter.reference.path { return page }
        guard let document = try? resources?.document(for: reference) else { return nil }
        return Scope(chapter: document.chapter, css: document.stylesheet, children: document.children)
    }

    private func definition(for address: String) -> Definition? {
        guard let reference = ReaderEPUBReference(href: address, from: page.chapter.reference.path),
              let fragment = reference.fragment else { return nil }
        if let cached = definitions[reference] { return cached }
        guard let rootScope = scope(for: reference), let root = rootScope.chapter.element(withFragment: fragment),
              isGradient(root) else { return nil }
        let coordinates = root.name == "radialgradient" ? ["cx", "cy", "fx", "fy", "r", "fr"] : ["x1", "y1", "x2", "y2"]
        var attributes: [String: String] = [:]
        var stops: [ReaderEPUBChapter.Element] = []
        var stopScope = rootScope.css
        var clonesStops = false
        var visited: Set<ReaderEPUBReference> = []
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
                stops = scope.children[element.path, default: []].filter { $0.name == "stop" && $0.namespace == ReaderEPUBMarkup.svgNamespace }
                stopScope = scope.css
                clonesStops = current != reference
            }
            guard let href = element.attributes["href"], let next = ReaderEPUBReference(href: href, from: current.path),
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
        var offset: CGFloat = 0
        let colors = stops.map { stop -> Stop in
            let root = clonesStops ? stop.path : nil
            let style = stop.attributes.merging(stopScope.declarations(for: stop, instanceRoot: root)) { _, value in value }
            let color = if ReaderEPUBCSSColor.isCurrent(style["stop-color"]) {
                style["color"].flatMap { $0 == "inherit" || ReaderEPUBCSSColor.isCurrent($0) ? nil : $0 } ?? inherited["color"]
            } else { style["stop-color"] }
            let rgb = ReaderEPUBCSSColor.resolve(color) ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let alpha = ReaderEPUBFixedPage.svgOpacity(style["stop-opacity"], inheriting: 1) ?? 1
            let position = ReaderEPUBFixedPage.length(stop.attributes["offset"], relative: 1) ?? 0
            offset = max(offset, min(1, position))
            var components = rgb.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
            components[3] *= alpha
            return Stop(position: offset, components: SIMD4(Double(components[0]), Double(components[1]),
                                                              Double(components[2]), Double(components[3])))
        }
        let supported = attributes["gradientTransform"].map { $0 == "none" || ReaderEPUBFixedPage.affine($0) != nil } ?? true
        let definition = Definition(radial: root.name == "radialgradient", attributes: attributes, space: space, stops: colors,
                                    supported: supported)
        definitions[reference] = definition
        return definition
    }

    private func colorStyle(at path: [Int], in scope: Scope) -> [String: String] {
        var values: [String: String] = [:]
        var path = path
        while let element = scope.chapter.element(at: path) {
            let style = scope.css.declarations(for: element)
            for key in ["color", "color-interpolation"] where values[key] == nil {
                if let value = style[key] ?? element.attributes[key], value != "inherit", !ReaderEPUBCSSColor.isCurrent(value) {
                    values[key] = value
                }
            }
            if path.isEmpty || values.count == 2 { break }
            path.removeLast()
        }
        return values
    }

    private func isGradient(_ element: ReaderEPUBChapter.Element) -> Bool {
        element.namespace == ReaderEPUBMarkup.svgNamespace && Self.elementNames.contains(element.name)
    }
}
