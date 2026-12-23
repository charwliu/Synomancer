import Foundation
import GraphicsCore

func svgNumbers(_ raw: String, limit: Int = 6) throws -> [Double] {
    var parser = SVGPathParser(bytes: Array(raw.utf8))
    var values = [Double]()
    parser.whitespace()
    while parser.cursor < parser.bytes.count {
        guard values.count < limit else { throw SVGError.limitExceeded }
        if values.count % 1024 == 0 { try Task.checkCancellation() }
        values.append(try parser.number())
        parser.whitespace()
    }
    return values
}

func svgTransform(_ raw: String?) throws -> Affine2D {
    guard let raw, raw != "none" else { return .identity }
    var result = Affine2D.identity
    var count = 0
    var rest = raw[...]
    while !rest.isEmpty {
        rest = rest.drop(while: \.isWhitespace)
        if rest.isEmpty { break }
        if rest.first == "," {
            guard count > 0 else { throw SVGError.invalidGeometry }
            rest = rest.dropFirst().drop(while: \.isWhitespace)
            guard !rest.isEmpty, rest.first != "," else { throw SVGError.invalidGeometry }
        }
        try Task.checkCancellation()
        count += 1
        guard count <= 4096 else { throw SVGError.limitExceeded }
        guard let start = rest.firstIndex(of: "("), let end = rest.firstIndex(of: ")"), start < end else {
            throw SVGError.invalidGeometry
        }
        let op = rest[..<start].trimmingCharacters(in: .whitespacesAndNewlines)
        let v = try svgNumbers(String(rest[rest.index(after: start)..<end]))
        rest = rest[rest.index(after: end)...]
        let m: Affine2D
        switch (op, v.count) {
        case ("matrix", 6): m = .init(a: v[0], b: v[1], c: v[2], d: v[3], tx: v[4], ty: v[5])
        case ("translate", 1...2): m = .init(translationX: v[0], y: v.count == 1 ? 0 : v[1])
        case ("scale", 1...2): m = .init(scaleX: v[0], y: v.count == 1 ? v[0] : v[1])
        case ("rotate", 1), ("rotate", 3):
            let x = v.count == 3 ? v[1] : 0, y = v.count == 3 ? v[2] : 0
            let angle = v[0] * (.pi / 180)
            let c = cos(angle), s = sin(angle)
            m = .init(a: c, b: s, c: -s, d: c, tx: x - c * x + s * y, ty: y - s * x - c * y)
        case ("skewX", 1): m = .init(a: 1, b: 0, c: tan(v[0] * .pi / 180), d: 1, tx: 0, ty: 0)
        case ("skewY", 1): m = .init(a: 1, b: tan(v[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
        default: throw SVGError.invalidGeometry
        }
        result = try Geometry64.compose(result, m)
    }
    return result
}

extension Affine2D {
    static let identity = Affine2D(translationX: 0, y: 0)
    init(translationX x: Double, y: Double) { self.init(a: 1, b: 0, c: 0, d: 1, tx: x, ty: y) }
    init(scaleX x: Double, y: Double) { self.init(a: x, b: 0, c: 0, d: y, tx: 0, ty: 0) }
    func map(_ p: Point2D) -> Point2D { Point2D(a * p.x + c * p.y + tx, b * p.x + d * p.y + ty) }
}

func svgViewBox(_ raw: String?) throws -> Rect2D? {
    try raw.map { raw -> Rect2D in
        let v = try svgNumbers(raw)
        guard v.count == 4 else { throw SVGError.invalidGeometry }
        let rect = Rect2D(origin: Point2D(v[0], v[1]), size: Size2D(width: v[2], height: v[3]))
        guard v[2] > 0, v[3] > 0 else { throw SVGError.invalidGeometry }
        return rect
    }
}

func svgMapping(_ box: Rect2D, _ size: Size2D, _ raw: String?) throws -> Affine2D {
    let parts = (raw ?? "xMidYMid meet").split(whereSeparator: { $0.isWhitespace })
    guard let align = parts.first, parts.count <= 2,
          parts.count == 1 || parts[1] == "slice" || parts[1] == "meet" else { throw SVGError.invalidGeometry }
    var x = size.width / box.size.width, y = size.height / box.size.height
    var tx = 0.0, ty = 0.0
    if align != "none" {
        let fractions = ["Min": 0.0, "Mid": 0.5, "Max": 1.0]
        guard align.count == 8, align.first == "x", align.dropFirst(4).first == "Y",
              let fx = fractions[String(align.dropFirst().prefix(3))],
              let fy = fractions[String(align.suffix(3))] else { throw SVGError.invalidGeometry }
        x = parts.last == "slice" ? max(x, y) : min(x, y)
        y = x
        tx = (size.width - x * box.size.width) * fx
        ty = (size.height - y * box.size.height) * fy
    }
    return Affine2D(a: x, b: 0, c: 0, d: y, tx: tx - x * box.origin.x, ty: ty - y * box.origin.y)
}
