import CoreGraphics
import Foundation

/// Resolves paint servers from one publication document. Gradient coordinates stay
/// in their own space until Core Graphics draws through the transformed path.
final class ReaderEPUBSVGGradients {
    static let elementNames: Set<String> = ["lineargradient", "radialgradient"]

    enum Paint {
        case empty
        case color(CGColor)
        case shading(CGShading, CGAffineTransform)
    }

    private enum Spread: String {
        case pad, repeatColors = "repeat", reflect
    }

    private struct Stop {
        let position: CGFloat
        let components: [CGFloat]
    }

    private struct Definition {
        let radial: Bool
        let attributes: [String: String]
        let space: CGColorSpace
        let stops: [Stop]
        let localTemplate: Bool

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

    private final class Ramp {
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
                Unmanaged<Ramp>.fromOpaque(info!).takeUnretainedValue().evaluate(input[0], into: output)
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

        private func evaluate(_ parameter: CGFloat, into output: UnsafeMutablePointer<CGFloat>) {
            var position = interval.lowerBound + parameter * (interval.upperBound - interval.lowerBound)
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
            let fraction = left.position == right.position ? 0 : (position - left.position) / (right.position - left.position)
            for component in 0..<4 {
                output[component] = left.components[component]
                    + fraction * (right.components[component] - left.components[component])
            }
            output[3] *= opacity
        }
    }

    private let chapter: ReaderEPUBChapter
    private let css: ReaderEPUBCSS
    private let children: [[Int]: [ReaderEPUBChapter.Element]]
    private var definitions: [String: Definition] = [:]
    private var inheritedColors: [[Int]: [String: String]] = [:]

    init(chapter: ReaderEPUBChapter, css: ReaderEPUBCSS, children: [[Int]: [ReaderEPUBChapter.Element]]) {
        self.chapter = chapter
        self.css = css
        self.children = children
    }

    func supportsPaint(_ source: String?, viewport: CGSize) -> Bool {
        guard let source, let address = ReaderEPUBCSS.address(in: source[...]) else { return true }
        guard address.url.hasPrefix("#"), let fragment = address.url.dropFirst().removingPercentEncoding else { return false }
        guard let definition = definition(for: fragment) else { return true }
        guard definition.localTemplate else { return false }
        guard definition.radial, definition.spread != .pad, definition.stops.count > 1 else { return true }
        let (focus, focalRadius, center, radius) = definition.circles(
            in: definition.userSpace ? viewport : CGSize(width: 1, height: 1))
        return radius == 0 || (center == focus && radius == focalRadius)
            || radius - focalRadius > hypot(center.x - focus.x, center.y - focus.y)
    }

    func paint(for fragment: String, bounds: CGRect, paintBounds: CGRect, viewport: CGSize, opacity: CGFloat,
               transform: CGAffineTransform) -> Paint? {
        guard let definition = definition(for: fragment), definition.localTemplate else { return nil }
        let attributes = definition.attributes
        let userSpace = definition.userSpace
        guard userSpace || (bounds.width > 0 && bounds.height > 0) else { return .empty }
        guard let last = definition.stops.last else { return .empty }
        func lastColor() -> Paint {
            var components = last.components
            components[3] *= opacity
            return CGColor(colorSpace: definition.space, components: components).map(Paint.color) ?? .empty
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
                guard expansion > drift else { return nil }
                let distance = corners.map { hypot($0.x - focus.x, $0.y - focus.y) }.max() ?? 0
                let lower = -focalRadius / expansion
                let upper = max(1, (distance - focalRadius) / (expansion - drift))
                guard lower.isFinite, upper.isFinite else { return nil }
                interval = lower...upper
            }
            guard let function = function(interval) else { return nil }
            shading = CGShading(radialSpace: definition.space, start: interpolate(focus, center, at: interval.lowerBound),
                                startRadius: max(0, focalRadius + (radius - focalRadius) * interval.lowerBound),
                                end: interpolate(focus, center, at: interval.upperBound),
                                endRadius: focalRadius + (radius - focalRadius) * interval.upperBound,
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

    private func definition(for fragment: String) -> Definition? {
        if let cached = definitions[fragment] { return cached }
        guard let root = chapter.element(withFragment: fragment), isGradient(root) else { return nil }
        let coordinates = root.name == "radialgradient" ? ["cx", "cy", "fx", "fy", "r", "fr"] : ["x1", "y1", "x2", "y2"]
        var attributes: [String: String] = [:]
        var stops: [ReaderEPUBChapter.Element] = []
        var visited: Set<[Int]> = []
        var localTemplate = true
        var template: ReaderEPUBChapter.Element? = root
        while let element = template, isGradient(element), visited.insert(element.path).inserted {
            let geometry = ["gradientUnits", "gradientTransform", "spreadMethod"] + (element.name == root.name ? coordinates : [])
            let style = css.declarations(for: element)
            for key in geometry where attributes[key] == nil {
                attributes[key] = (key == "gradientTransform" ? style["transform"] : nil)
                    ?? element.attributes[key] ?? element.attributes[key.lowercased()]
            }
            if stops.isEmpty {
                stops = children[element.path, default: []].filter { $0.name == "stop" && $0.namespace == ReaderEPUBMarkup.svgNamespace }
            }
            guard let href = element.attributes["href"], !href.isEmpty else { break }
            guard href.hasPrefix("#") else {
                localTemplate = false
                break
            }
            template = href.dropFirst().removingPercentEncoding.flatMap(chapter.element(withFragment:))
        }
        let inherited = colorStyle(at: root.path)
        let linear = inherited["color-interpolation"]?.lowercased() == "linearrgb"
        let space = CGColorSpace(name: linear ? CGColorSpace.linearSRGB : CGColorSpace.sRGB)!
        var offset: CGFloat = 0
        let colors = stops.map { stop -> Stop in
            let style = stop.attributes.merging(css.declarations(for: stop)) { _, value in value }
            let color = style["stop-color"] == "currentColor" ?
                (style["color"] ?? inherited["color"]) : style["stop-color"]
            let rgb = ReaderEPUBFixedPage.color(color) ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let alpha = ReaderEPUBFixedPage.length(style["stop-opacity"], relative: 1) ?? 1
            let position = ReaderEPUBFixedPage.length(stop.attributes["offset"], relative: 1) ?? 0
            offset = max(offset, min(1, position))
            var components = rgb.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
            components[3] *= min(1, max(0, alpha))
            return Stop(position: offset, components: components)
        }
        let definition = Definition(radial: root.name == "radialgradient", attributes: attributes, space: space, stops: colors,
                                    localTemplate: localTemplate)
        definitions[fragment] = definition
        return definition
    }

    private func colorStyle(at path: [Int]) -> [String: String] {
        if let cached = inheritedColors[path] { return cached }
        var values = path.isEmpty ? [:] : colorStyle(at: Array(path.dropLast()))
        if let element = chapter.element(at: path) {
            let style = css.declarations(for: element)
            for key in ["color", "color-interpolation"] {
                if let value = style[key] ?? element.attributes[key], value != "inherit", value != "currentColor" {
                    values[key] = value
                }
            }
        }
        inheritedColors[path] = values
        return values
    }

    private func isGradient(_ element: ReaderEPUBChapter.Element) -> Bool {
        element.namespace == ReaderEPUBMarkup.svgNamespace && Self.elementNames.contains(element.name)
    }
}
