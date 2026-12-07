import CoreGraphics
import Foundation

struct ReaderEPUBBoxInsets {
    var top: CGFloat = 0
    var right: CGFloat = 0
    var bottom: CGFloat = 0
    var left: CGFloat = 0

    func inset(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + left, y: rect.minY + top,
               width: max(0, rect.width - left - right), height: max(0, rect.height - top - bottom))
    }

    func scaled(by factor: CGFloat) -> Self {
        Self(top: top * factor, right: right * factor, bottom: bottom * factor, left: left * factor)
    }
}

struct ReaderEPUBBoxCorners {
    private static let names = ["border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius"]
    static let properties = Set(names + ["border-radius"])

    private let horizontal: [CGFloat]
    private let vertical: [CGFloat]

    init(horizontal: [CGFloat], vertical: [CGFloat], size: CGSize) {
        let sides = [(size.width, horizontal[0] + horizontal[1]), (size.width, horizontal[3] + horizontal[2]),
                     (size.height, vertical[0] + vertical[3]), (size.height, vertical[1] + vertical[2])]
        let factor = sides.reduce(CGFloat(1)) { $1.1 > 0 ? min($0, $1.0 / $1.1) : $0 }
        self.horizontal = horizontal.map { $0 * factor }
        self.vertical = vertical.map { $0 * factor }
    }

    init(style: [String: String], size: CGSize, coordinates: ReaderEPUBClipCoordinates) {
        let radii = Self.names.map { name -> (CGFloat, CGFloat) in
            let values = ReaderEPUBCSS.words(in: (style[name] ?? "")[...])
            let lengths = values.compactMap { ReaderEPUBCSSMeasurement(String($0), nonnegative: true, allowsViewportUnits: true) }
            guard lengths.count == values.count, (1...2).contains(lengths.count) else { return (0, 0) }
            return (coordinates.length(lengths[0], relative: size.width), coordinates.length(lengths.last!, relative: size.height))
        }
        self.init(horizontal: radii.map { $0.0 }, vertical: radii.map { $0.1 }, size: size)
    }

    var isRounded: Bool { zip(horizontal, vertical).contains { $0.0 > 0 && $0.1 > 0 } }

    static func expand<T>(_ values: [T]) -> [T] {
        let second = values.count > 1 ? values[1] : values[0]
        return [values[0], second, values.count > 2 ? values[2] : values[0], values.count > 3 ? values[3] : second]
    }

    static func declarations(_ value: String) -> [String: String] {
        let normalized = value.lowercased()
        if normalized.contains("var(") || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(normalized) {
            return Dictionary(uniqueKeysWithValues: names.map { ($0, value) })
        }
        let axes = ReaderEPUBCSS.components(value[...], separatedBy: "/")
        guard (1...2).contains(axes.count) else { return [:] }
        func list(_ axis: Substring) -> [Substring]? {
            let values = ReaderEPUBCSS.words(in: axis)
            guard (1...4).contains(values.count), values.allSatisfy({
                ReaderEPUBCSSMeasurement(String($0), nonnegative: true, allowsViewportUnits: true) != nil
            }) else { return nil }
            return expand(values)
        }
        guard let horizontal = list(axes[0]), let vertical = list(axes.last!) else { return [:] }
        return Dictionary(uniqueKeysWithValues: names.indices.map { (names[$0], "\(horizontal[$0]) \(vertical[$0])") })
    }

    func inset(_ insets: ReaderEPUBBoxInsets, in rect: CGRect) -> CGPath {
        let inner = insetGeometry(insets, in: rect)
        return inner.corners.path(in: inner.rect)
    }

    func insetGeometry(_ insets: ReaderEPUBBoxInsets, in rect: CGRect) -> (rect: CGRect, corners: Self) {
        let inner = insets.inset(rect)
        let fromX = [insets.left, insets.right, insets.right, insets.left]
        let fromY = [insets.top, insets.top, insets.bottom, insets.bottom]
        let reduced = Self(horizontal: zip(horizontal, fromX).map { max(0, $0.0 - $0.1) },
                           vertical: zip(vertical, fromY).map { max(0, $0.0 - $0.1) }, size: inner.size)
        return (inner, reduced)
    }

    func spreadPath(by distance: CGFloat, in rect: CGRect, offset: CGSize) -> CGPath {
        let spread = ReaderEPUBBoxInsets(top: -distance, right: -distance, bottom: -distance, left: -distance)
        let bounds = spread.inset(rect).offsetBy(dx: offset.width, dy: offset.height)
        func adjusted(_ radius: CGFloat) -> CGFloat {
            if distance > 0, radius < distance {
                let ratio = radius / distance - 1
                return radius + distance * (1 + ratio * ratio * ratio)
            }
            return max(0, radius + distance)
        }
        return Self(horizontal: horizontal.map(adjusted), vertical: vertical.map(adjusted), size: bounds.size).path(in: bounds)
    }

    static func vertices(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
    }

    func centers(in rect: CGRect) -> [CGPoint] {
        Self.vertices(of: rect).enumerated().map { index, point in
            let x = horizontal[index], y = vertical[index]
            guard x > 0, y > 0 else { return point }
            return CGPoint(x: point.x + (index == 0 || index == 3 ? x : -x),
                           y: point.y + (index < 2 ? y : -y))
        }
    }

    func path(in rect: CGRect) -> CGPath {
        guard !rect.isEmpty else { return CGMutablePath() }
        guard isRounded else { return CGPath(rect: rect, transform: nil) }
        let points = Self.vertices(of: rect)
        let centers = self.centers(in: rect)
        let path = CGMutablePath()
        let start = vertical[0] > 0 ? horizontal[0] : 0
        path.move(to: CGPoint(x: rect.minX + start, y: rect.minY))
        for (order, index) in [1, 2, 3, 0].enumerated() {
            let point = points[index]
            let x = horizontal[index], y = vertical[index]
            guard x > 0, y > 0 else { path.addLine(to: point); continue }
            let center = centers[index]
            let transform = CGAffineTransform(a: x, b: 0, c: 0, d: y, tx: center.x, ty: center.y)
            path.addRelativeArc(center: .zero, radius: 1, startAngle: CGFloat(order - 1) * .pi / 2,
                                delta: .pi / 2, transform: transform)
        }
        path.closeSubpath()
        return path
    }
}

/// Border declarations and resolved sides shared by CSS boxes and table grids.
struct ReaderEPUBBoxBorder: Equatable {
    enum Side: String, CaseIterable { case top, right, bottom, left }

    enum Style: String, CaseIterable {
        case none, inset, groove, outset, ridge, dotted, dashed, solid, double, hidden
        var priority: Int { Self.allCases.firstIndex(of: self)! }
    }

    let width: CGFloat
    let style: Style
    let color: CGColor

    var visibleWidth: CGFloat { style == .hidden ? 0 : width }

    private enum Component: String, CaseIterable { case width, style, color }

    private static let shorthandKeys: [String: [String]] = {
        var values: [String: [String]] = [:]
        for component in Component.allCases {
            values["border-\(component.rawValue)"] = Side.allCases.map { key($0, component) }
        }
        for side in Side.allCases {
            values["border-\(side.rawValue)"] = Component.allCases.map { key(side, $0) }
        }
        values["border"] = Side.allCases.flatMap { side in Component.allCases.map { key(side, $0) } }
        return values
    }()

    static let properties = Set(shorthandKeys.keys).union(shorthandKeys.values.joined())

    private static func key(_ side: Side, _ component: Component) -> String {
        "border-\(side.rawValue)-\(component.rawValue)"
    }

    static func isShorthand(_ property: String) -> Bool { shorthandKeys[property] != nil }

    static func expand(_ property: String, value: String) -> [String: String]? {
        guard let keys = shorthandKeys[property] else { return nil }
        if value.lowercased().contains("var(") || ["inherit", "initial", "unset", "revert", "revert-layer"].contains(value.lowercased()) {
            return Dictionary(uniqueKeysWithValues: keys.map { ($0, value) })
        }
        let tokens = ReaderEPUBCSS.words(in: value[...]).map { $0.lowercased() }
        func valid(_ token: String, as component: Component) -> Bool {
            switch component {
            case .width: return !token.hasSuffix("%") && width(token, em: 16) != nil
            case .style: return Style(rawValue: token) != nil
            case .color: return token == "currentcolor" || ReaderEPUBCSSGradient.resolvedColor(token) != nil
            }
        }
        if let component = Component(rawValue: String(property.dropFirst("border-".count))) {
            guard (1...4).contains(tokens.count), tokens.allSatisfy({ valid($0, as: component) }) else { return [:] }
            let values = [tokens[0], tokens.count > 1 ? tokens[1] : tokens[0],
                          tokens.count > 2 ? tokens[2] : tokens[0], tokens.count > 3 ? tokens[3] : tokens[tokens.count > 1 ? 1 : 0]]
            return Dictionary(uniqueKeysWithValues: zip(keys, values))
        }
        var values: [Component: String] = [:]
        for token in tokens {
            guard let component = Component.allCases.first(where: { valid(token, as: $0) }),
                  values[component] == nil else { return [:] }
            values[component] = token
        }
        let sides = keys.count == 3 ? [String(property.dropFirst("border-".count))] : Side.allCases.map(\.rawValue)
        return Dictionary(uniqueKeysWithValues: sides.flatMap { side in
            [("border-\(side)-width", values[.width] ?? "medium"),
             ("border-\(side)-style", values[.style] ?? "none"),
             ("border-\(side)-color", values[.color] ?? "currentcolor")]
        })
    }

    static func width(_ token: String, em: CGFloat) -> CGFloat? {
        switch token.lowercased() {
        case "thin": return 1
        case "medium": return 3
        case "thick": return 5
        default:
            return ReaderEPUBFixedPage.length(token, em: em).flatMap { $0 >= 0 && !token.hasSuffix("%") ? $0 : nil }
        }
    }

    static func resolve(_ style: [String: String], fallback: CGFloat = 0,
                        typography: () -> (em: CGFloat, color: CGColor?)) -> [Side: Self] {
        guard style["display"] != "none", style["visibility"] != "hidden" else { return [:] }
        var metrics: (em: CGFloat, color: CGColor?)?
        var result: [Side: Self] = [:]
        for side in Side.allCases {
            let authored = style[Self.key(side, .style)].flatMap { Style(rawValue: $0.lowercased()) }
            let lineStyle = authored ?? (fallback > 0 ? .solid : .none)
            guard lineStyle != .none else { continue }
            if metrics == nil { metrics = typography() }
            let width = style[Self.key(side, .width)].flatMap { Self.width($0, em: metrics?.em ?? 16) }
                ?? (authored == nil && fallback > 0 ? fallback : 3)
            guard width > 0 || lineStyle == .hidden else { continue }
            let color = ReaderEPUBCSSGradient.resolvedColor(style[Self.key(side, .color)])
                ?? metrics?.color ?? CGColor(gray: 0, alpha: 1)
            result[side] = Self(width: width, style: lineStyle, color: color)
        }
        return result
    }

    static func insets(for sides: [Side: Self]) -> ReaderEPUBBoxInsets {
        ReaderEPUBBoxInsets(top: sides[.top]?.visibleWidth ?? 0, right: sides[.right]?.visibleWidth ?? 0,
                            bottom: sides[.bottom]?.visibleWidth ?? 0, left: sides[.left]?.visibleWidth ?? 0)
    }

    func shade(_ fraction: CGFloat) -> CGColor {
        guard let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components
        else { return color }
        func mix(_ value: CGFloat) -> CGFloat { fraction > 0 ? value + (1 - value) * fraction : value * (1 + fraction) }
        return CGColor(srgbRed: mix(rgb[0]), green: mix(rgb[1]), blue: mix(rgb[2]), alpha: color.alpha)
    }

    static func paints(for sides: [Side: Self], in rect: CGRect, corners: ReaderEPUBBoxCorners)
        -> [(path: CGPath, color: CGColor)] {
        guard !sides.isEmpty, !rect.isEmpty else { return [] }
        let insets = insets(for: sides)
        let outer = corners.path(in: rect)
        let padding = corners.insetGeometry(insets, in: rect)
        let inner = padding.corners.path(in: padding.rect)
        let borderRing = outer.subtracting(inner)
        guard !borderRing.isEmpty else { return [] }
        if let top = sides[.top], top.style == .solid, top.color.alpha > 0,
           Side.allCases.allSatisfy({ sides[$0] == top }) {
            return [(borderRing, top.color)]
        }
        let outside = ReaderEPUBBoxCorners.vertices(of: rect)
        // Divide the entire curved ring. The padding rectangle's vertices can lie in the ring.
        let inside = padding.corners.centers(in: padding.rect)
        func edge(at fraction: CGFloat) -> CGPath { corners.inset(insets.scaled(by: fraction), in: rect) }
        let pieces = Side.allCases.enumerated().flatMap { index, side -> [(path: CGPath, color: CGColor)] in
            guard let border = sides[side], border.visibleWidth > 0, border.color.alpha > 0 else { return [] }
            let next = (index + 1) % outside.count
            let region = CGMutablePath()
            region.addLines(between: [outside[index], outside[next], inside[next], inside[index]])
            region.closeSubpath()
            func part(_ lower: CGFloat, _ upper: CGFloat) -> CGPath {
                let start = lower == 0 ? outer : edge(at: lower)
                let end = upper == 1 ? inner : edge(at: upper)
                return start.subtracting(end).intersection(region)
            }
            let darkSide = side == .top || side == .left
            switch border.style {
            case .none, .hidden: return []
            case .solid: return [(borderRing.intersection(region), border.color)]
            case .double: return [(part(0, 1.0 / 3), border.color), (part(2.0 / 3, 1), border.color)]
            case .inset, .outset:
                let dark = (border.style == .inset) == darkSide
                return [(borderRing.intersection(region), border.shade(dark ? -0.28 : 0.28))]
            case .groove, .ridge:
                let dark = (border.style == .groove) == darkSide
                return [(part(0, 0.5), border.shade(dark ? -0.28 : 0.28)),
                        (part(0.5, 1), border.shade(dark ? 0.28 : -0.28))]
            case .dotted, .dashed:
                let dotted = border.style == .dotted
                let width = border.width
                let dashes = dotted ? [width * 0.01, 2 * width] : [3 * width, 2 * width]
                guard 2 * (rect.width + rect.height) / (dashes[0] + dashes[1]) <= 1024 else {
                    return [(borderRing.intersection(region), border.color)]
                }
                let dashed = edge(at: 0.5).copy(dashingWithPhase: 0, lengths: dashes)
                let outline = dashed.copy(strokingWithWidth: width, lineCap: dotted ? .round : .butt,
                                          lineJoin: .miter, miterLimit: 2)
                return [(outline.intersection(borderRing).intersection(region), border.color)]
            }
        }
        var paints: [(path: CGPath, color: CGColor)] = []
        for piece in pieces where !piece.path.isEmpty {
            if let index = paints.firstIndex(where: { $0.color == piece.color }) {
                paints[index].path = paints[index].path.union(piece.path)
            } else {
                paints.append(piece)
            }
        }
        return paints
    }
}
