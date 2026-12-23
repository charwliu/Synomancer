import Foundation
import CoreGraphics

func svgNumbers(_ raw: String) throws -> [Double] {
    var parser = SVGPathParser(bytes: Array(raw.utf8))
    var values = [Double]()
    parser.whitespace()
    while parser.cursor < parser.bytes.count {
        guard values.count < 1_000_000 else { throw MVGError.capacityExceeded }
        do { values.append(try parser.number()) } catch { throw MVGError.invalidGeometry }
        parser.whitespace()
    }
    return values
}

func svgLength(_ value: String?, _ base: Double, _ fallback: Double = 0) throws -> Double {
    guard var text = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return fallback }
    var factor = 1.0
    for (suffix, scale) in [("%", base / 100), ("px", 1), ("pt", 96 / 72.0), ("in", 96),
                            ("cm", 96 / 2.54), ("mm", 96 / 25.4), ("pc", 16)] where text.hasSuffix(suffix) {
        text.removeLast(suffix.count)
        factor = scale
        break
    }
    guard let n = Double(text), (n * factor).isFinite else { throw MVGError.invalidGeometry }
    return n * factor
}

func svgTransform(_ raw: String?) throws -> Matrix64 {
    guard let raw, raw != "none" else { return .identity }
    var result = Matrix64.identity
    var rest = raw[...]
    while !rest.isEmpty {
        rest = rest.drop(while: { $0.isWhitespace || $0 == "," })
        if rest.isEmpty { break }
        guard let start = rest.firstIndex(of: "("), let end = rest.firstIndex(of: ")"), start < end else {
            throw MVGError.invalidGeometry
        }
        let op = rest[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
        let v = try svgNumbers(String(rest[rest.index(after: start)..<end]))
        rest = rest[rest.index(after: end)...]
        let m: Matrix64
        switch (op, v.count) {
        case ("matrix", 6): m = .init(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        case ("translate", 1...2): m = .init(translationX: v[0], y: v.count == 1 ? 0 : v[1])
        case ("scale", 1...2): m = .init(scaleX: v[0], y: v.count == 1 ? v[0] : v[1])
        case ("rotate", 1), ("rotate", 3):
            let x = v.count == 3 ? v[1] : 0, y = v.count == 3 ? v[2] : 0
            m = Matrix64(translationX: x, y: y).rotated(by: v[0] * .pi / 180).translatedBy(x: -x, y: -y)
        case ("skewX", 1): m = .init(a: 1, b: 0, c: tan(v[0] * .pi / 180), d: 1, tx: 0, ty: 0)
        case ("skewY", 1): m = .init(a: 1, b: tan(v[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
        default: throw MVGError.invalidGeometry
        }
        result = try result.compose(m).checked()
    }
    return result
}

extension CGSize {
    var svgDiagonal: Double { hypot(width, height) / sqrt(2.0) }
}

extension SVGRecording {
    func shape(_ node: SVGNode) throws -> Path64 {
        let a = node.attributes
        func x(_ key: String) throws -> Double { try svgLength(a[key], user.width) }
        func y(_ key: String) throws -> Double { try svgLength(a[key], user.height) }
        switch node.name {
        case "path":
            var parser = SVGPathParser(bytes: Array((a["d"] ?? "").utf8))
            return try parser.parse()
        case "rect":
            let w = try x("width"), h = try y("height")
            let rx = try svgLength(a["rx"] ?? a["ry"], user.width)
            let ry = try svgLength(a["ry"] ?? a["rx"], user.height)
            guard min(w, h, rx, ry) >= 0 else { throw MVGError.invalidGeometry }
            if w == 0 || h == 0 { return [] }
            let rect = try CGRect(x: x("x"), y: y("y"), width: w, height: h)
            if rx == 0 || ry == 0 { return rect.mvgPath }
            return CGPath(roundedRect: rect, cornerWidth: min(rx, w / 2), cornerHeight: min(ry, h / 2),
                          transform: nil).elements64
        case "circle", "ellipse":
            let r = try svgLength(a["r"], user.svgDiagonal)
            let rx = try node.name == "circle" ? r : x("rx")
            let ry = try node.name == "circle" ? r : y("ry")
            guard min(rx, ry) >= 0 else { throw MVGError.invalidGeometry }
            if rx == 0 || ry == 0 { return [] }
            let rect = try CGRect(x: x("cx") - rx, y: y("cy") - ry, width: 2 * rx, height: 2 * ry)
            guard rect.validMVGRect else { throw MVGError.invalidGeometry }
            return CGPath(ellipseIn: rect, transform: nil).elements64
        case "line":
            return try [.move(.init(x("x1"), y("y1"))), .line(.init(x("x2"), y("y2")))]
        case "polygon", "polyline":
            let nums = try svgNumbers(a["points"] ?? "")
            guard nums.count.isMultiple(of: 2) else { throw MVGError.invalidGeometry }
            var path = Path64()
            for i in stride(from: 0, to: nums.count, by: 2) {
                let p = Point64(nums[i], nums[i + 1])
                path.append(i == 0 ? .move(p) : .line(p))
            }
            if !path.isEmpty && node.name == "polygon" { path.append(.close) }
            return path
        default: throw MVGError.unsupportedFeature
        }
    }
}
