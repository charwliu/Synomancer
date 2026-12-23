// Adapted from MVG/SVGPath. Keep path data in shared double-precision geometry.
import Foundation
import GraphicsCore

extension Point2D {
    init(_ x: Double, _ y: Double) { self.init(x: x, y: y) }
    static let zero = Point2D(0, 0)
    static func + (a: Self, b: Self) -> Self { Self(a.x + b.x, a.y + b.y) }
    static func - (a: Self, b: Self) -> Self { Self(a.x - b.x, a.y - b.y) }
}

private extension Point2D {
    func checked() throws -> Point2D {
        guard x.isFinite, y.isFinite else { throw SVGError.invalidGeometry }
        return self
    }
}

private extension Array where Element == PathElement2D {
    mutating func arc(
        from start: Point2D, to end: Point2D, radii: Point2D, rotation: Double,
        large: Bool, sweep: Bool
    ) throws {
        guard start != end else { return }
        var rx = abs(radii.x)
        var ry = abs(radii.y)
        guard rx > 0, ry > 0 else {
            append(.line(end))
            return
        }
        let angle = rotation * .pi / 180
        let c = cos(angle)
        let s = sin(angle)
        let dx = (start.x - end.x) / 2
        let dy = (start.y - end.y) / 2
        var x = (c * dx + s * dy) / rx
        var y = (-s * dx + c * dy) / ry
        let length = hypot(x, y)
        guard length > 0, length.isFinite else { throw SVGError.invalidGeometry }
        if length > 1 {
            rx *= length
            ry *= length
            x /= length
            y /= length
        }
        let k = (large == sweep ? -1.0 : 1.0) * sqrt(Swift.max(0, 1 / (x * x + y * y) - 1))
        let cx = k * y
        let cy = -k * x
        let theta = atan2(y - cy, x - cx)
        var delta = atan2(-y - cy, -x - cx) - theta
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        guard delta.isFinite else { throw SVGError.invalidGeometry }
        let n = Swift.max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(n)
        let tangent = 4 / 3 * tan(step / 4)
        func at(_ a: Double, _ t: Double) -> Point2D {
            let u = rx * (cx + cos(a) - t * sin(a))
            let v = ry * (cy + sin(a) + t * cos(a))
            return Point2D(
                c * u - s * v + start.x - dx, s * u + c * v + start.y - dy)
        }
        for i in 0..<n {
            let a = theta + Double(i) * step
            let b = a + step
            try append(.cubic(at(a, tangent).checked(), at(b, -tangent).checked(),
                              i == n - 1 ? end : at(b, 0).checked()))
        }
    }
}

struct SVGPathParser {
    let bytes: [UInt8]
    var cursor = 0
    var arcInteriors = Set<Int>()
    var allowComma = false
    var next: UInt8 { cursor < bytes.count ? bytes[cursor] : 0 }
    var digit: Bool { next >= 48 && next <= 57 }
    mutating func whitespace() {
        while next == 32 || next == 9 || next == 10 || next == 13 { cursor += 1 }
    }
    mutating func separator() {
        whitespace()
        defer { allowComma = true }
        if next == 44 && allowComma {
            cursor += 1
            whitespace()
        }
    }
    mutating func number() throws -> Double {
        separator()
        let start = cursor
        if next == 43 || next == 45 { cursor += 1 }
        while digit { cursor += 1 }
        if next == 46 {
            cursor += 1
            while digit { cursor += 1 }
        }
        if next == 101 || next == 69 {
            cursor += 1
            if next == 43 || next == 45 { cursor += 1 }
            while digit { cursor += 1 }
        }
        guard let n = Double(String(decoding: bytes[start..<cursor], as: UTF8.self)), n.isFinite else {
            throw SVGError.invalidGeometry
        }
        return n
    }
    mutating func point(_ base: Point2D) throws -> Point2D {
        try (base + Point2D(number(), number())).checked()
    }
    mutating func flag() throws -> Bool {
        separator()
        guard next == 48 || next == 49 else { throw SVGError.invalidGeometry }
        defer { cursor += 1 }
        return next == 49
    }
    mutating func parse(limit: Int) throws -> [PathElement2D] {
        var path = [PathElement2D]()
        var operations = 0
        var op: Character = " "
        var relative = false
        var current = Point2D.zero
        var start = Point2D.zero
        var cubic: Point2D?
        var quad: Point2D?
        while true {
            whitespace()
            guard path.count <= limit else { throw SVGError.limitExceeded }
            if cursor == bytes.count { return path }
            if path.count >= limit { throw SVGError.limitExceeded }
            if operations % 1024 == 0 { try Task.checkCancellation() }
            operations += 1
            guard operations <= limit else { throw SVGError.limitExceeded }
            if (65...90).contains(next) || (97...122).contains(next) {
                allowComma = false
                relative = next >= 97
                op = Character(UnicodeScalar(next & 0xdf))
                cursor += 1
            }
            if path.isEmpty && op != "M" { throw SVGError.invalidGeometry }
            let base = relative ? current : .zero
            let oldCubic = cubic
            let oldQuad = quad
            cubic = nil
            quad = nil
            switch op {
            case "M":
                current = try point(base)
                path.append(.move(current))
                start = current
                op = "L"
            case "H":
                current = try Point2D(base.x + number(), current.y).checked()
                path.append(.line(current))
            case "V":
                current = try Point2D(current.x, base.y + number()).checked()
                path.append(.line(current))
            case "L":
                current = try point(base)
                path.append(.line(current))
            case "C", "S":
                let a = try op == "C" ? point(base) : (current + (current - (oldCubic ?? current))).checked()
                let b = try point(base)
                current = try point(base)
                path.append(.cubic(a, b, current))
                cubic = b
            case "Q", "T":
                let a = try op == "Q" ? point(base) : (current + (current - (oldQuad ?? current))).checked()
                current = try point(base)
                path.append(.quad(a, current))
                quad = a
            case "A":
                let radii = try point(.zero)
                let rotation = try number()
                let large = try flag()
                let sweep = try flag()
                let p = try point(base)
                let first = path.count
                try path.arc(
                    from: current, to: p, radii: radii, rotation: rotation, large: large, sweep: sweep)
                if path.count > first + 1 { arcInteriors.formUnion(first..<(path.count - 1)) }
                current = p
            case "Z":
                path.append(.close)
                current = start
                op = " "
            default: throw SVGError.invalidGeometry
            }
        }
    }
}

extension SVGDocument {
    /// Parse an isolated d attribute with the same bounded scanner used by documents.
    @_spi(MVG) @_spi(EBook) public static func pathData(_ value: String) throws -> [PathElement2D] {
        try Task.checkCancellation()
        var parser = SVGPathParser(bytes: Array(value.utf8))
        return try parser.parse(limit: 1_000_000)
    }
}
