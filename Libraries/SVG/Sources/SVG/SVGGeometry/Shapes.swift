import Foundation
import GraphicsCore
@_spi(Values) import CSS

extension Size2D {
    var diagonal: Double { hypot(width, height) / sqrt(2) }
    func checked() throws -> Self {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { throw SVGError.invalidGeometry }
        return self
    }
}

func svgLength(_ token: String?, basis: Double, viewport: Size2D, fallback: Double = 0) throws -> Double {
    guard let token, token != "auto" else { return fallback }
    let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
    if let n = Double(value), n.isFinite { return n }
    guard let expression = CSSNumeric(value, allowsViewportUnits: true, allowsFontMetrics: false) else {
        throw SVGError.invalidGeometry
    }
    return try expression.resolve(in: CSSLengthContext(basis: basis, em: 16, rem: 16, ex: 0, ch: 0, viewport: viewport))
}

struct Shapes {
    let user: Size2D
    let style: CSSComputedStyle
    let node: Element

    func x(_ key: String, fallback: Double = 0) throws -> Double {
        try svgLength(style[key]?.tokens ?? node.attributes[key], basis: user.width, viewport: user, fallback: fallback)
    }
    func y(_ key: String, fallback: Double = 0) throws -> Double {
        try svgLength(style[key]?.tokens ?? node.attributes[key], basis: user.height, viewport: user, fallback: fallback)
    }

    func path() throws -> [PathElement2D] {
        if let path = node.geometry { return path }
        switch node.name {
        case "rect":
            let w = try x("width"), h = try y("height")
            let rx = try x("rx"), ry = try y("ry")
            let autoX = (style["rx"]?.tokens ?? "auto") == "auto"
            let autoY = (style["ry"]?.tokens ?? "auto") == "auto"
            return try rounded(x("x"), y("y"), w, h, autoX ? ry : rx, autoY ? rx : ry)
        case "circle", "ellipse":
            let r = try svgLength(style["r"]?.tokens, basis: user.diagonal, viewport: user)
            let rx = try node.name == "circle" ? r : x("rx")
            let ry = try node.name == "circle" ? r : y("ry")
            return try rounded(x("cx") - rx, y("cy") - ry, rx * 2, ry * 2, rx, ry)
        case "line":
            return try [.move(Point2D(x("x1"), y("y1"))), .line(Point2D(x("x2"), y("y2")))]
        default: throw SVGError.unsupported(node.name)
        }
    }

    private func rounded(_ x: Double, _ y: Double, _ w: Double, _ h: Double,
                         _ rx: Double, _ ry: Double) throws -> [PathElement2D] {
        let right = x + w, bottom = y + h
        guard min(w, h, rx, ry) >= 0, right.isFinite, bottom.isFinite else { throw SVGError.invalidGeometry }
        if w == 0 || h == 0 { return [] }
        if rx == 0 || ry == 0 {
            return [.move(.init(x, y)), .line(.init(right, y)), .line(.init(right, bottom)), .line(.init(x, bottom)), .close]
        }
        let a = min(rx, w / 2), b = min(ry, h / 2)
        let k = 1 - 4 * tan(Double.pi / 8) / 3
        let u = a * k, v = b * k
        var path: [PathElement2D] = [.move(.init(x + a, y))]
        if a < w / 2 { path.append(.line(.init(right - a, y))) }
        path.append(.cubic(.init(right - u, y), .init(right, y + v), .init(right, y + b)))
        if b < h / 2 { path.append(.line(.init(right, bottom - b))) }
        path.append(.cubic(.init(right, bottom - v), .init(right - u, bottom), .init(right - a, bottom)))
        if a < w / 2 { path.append(.line(.init(x + a, bottom))) }
        path.append(.cubic(.init(x + u, bottom), .init(x, bottom - v), .init(x, bottom - b)))
        if b < h / 2 { path.append(.line(.init(x, y + b))) }
        path.append(.cubic(.init(x, y + v), .init(x + u, y), .init(x + a, y)))
        path.append(.close)
        return path
    }
}

// These coordinates are independent of the viewport. Parse them once per XML node,
// including definitions referenced by multiple use instances.
extension Element {
    mutating func fixedPath(limit: Int) throws -> [PathElement2D]? {
        switch name {
        case "path":
            var parser = SVGPathParser(bytes: Array((attributes["d"] ?? "").utf8))
            let result = try parser.parse(limit: limit)
            arcInteriors = parser.arcInteriors
            return result
        case "polygon", "polyline":
            let values = try svgNumbers(attributes["points"] ?? "", limit: limit * 2)
            guard values.count.isMultiple(of: 2) else { throw SVGError.invalidGeometry }
            var result: [PathElement2D] = []
            for i in stride(from: 0, to: values.count, by: 2) {
                let p = Point2D(values[i], values[i + 1])
                result.append(i == 0 ? .move(p) : .line(p))
            }
            if !result.isEmpty && name == "polygon" { result.append(.close) }
            return result
        default: return nil
        }
    }
}
