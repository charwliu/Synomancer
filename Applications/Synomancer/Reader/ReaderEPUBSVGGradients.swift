import CoreGraphics
import Foundation

/// Resolves paint servers from the reading document and its packaged SVG resources. Gradient coordinates stay
/// in their own space until Core Graphics draws through the transformed path.
final class ReaderEPUBSVGGradients {
    typealias Paint = ReaderEPUBFixedPage.Vector.Paint.Source
    static let elementNames: Set<String> = ["lineargradient", "radialgradient"]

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

    func supportsPaint(_ source: String?, viewport: CGSize) -> Bool {
        guard let source, let address = ReaderEPUBCSS.address(in: source[...]) else { return true }
        guard let definition = definition(for: address.url) else { return true }
        guard definition.supported else { return false }
        guard definition.radial, definition.spread != .pad, definition.stops.count > 1 else { return true }
        let (focus, focalRadius, center, radius) = definition.circles(
            in: definition.userSpace ? viewport : CGSize(width: 1, height: 1))
        let drift = hypot(center.x - focus.x, center.y - focus.y)
        return radius == 0 || radius <= focalRadius || radius - focalRadius != drift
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
                if expansion <= -drift { return .empty }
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
            let color = if style["stop-color"] == "currentColor" {
                style["color"].flatMap { $0 == "inherit" || $0 == "currentColor" ? nil : $0 } ?? inherited["color"]
            } else { style["stop-color"] }
            let rgb = ReaderEPUBFixedPage.color(color) ?? CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let alpha = ReaderEPUBFixedPage.length(style["stop-opacity"], relative: 1) ?? 1
            let position = ReaderEPUBFixedPage.length(stop.attributes["offset"], relative: 1) ?? 0
            offset = max(offset, min(1, position))
            var components = rgb.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
            components[3] *= min(1, max(0, alpha))
            return Stop(position: offset, components: components)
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
                if let value = style[key] ?? element.attributes[key], value != "inherit", value != "currentColor" {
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
