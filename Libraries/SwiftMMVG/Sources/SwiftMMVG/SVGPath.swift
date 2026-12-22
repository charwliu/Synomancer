import Foundation

private extension Point {
    func checked() throws -> Point {
        guard x.isFinite, y.isFinite else { throw VectorError.invalidGeometry }
        return self
    }
}

extension VectorPath {
    /// Parse an SVG path's d attribute. Arcs are split into cubic segments of at most 90°.
    public init(svgPath: String) throws {
        var parser = PathParser(bytes: Array(svgPath.utf8))
        self = try parser.parse()
    }

    public var svgPath: String {
        func pair(_ p: Point) -> String { "\(p.x),\(p.y)" }
        return commands.map { command in
            switch command {
            case .move(let p): return "M" + pair(p)
            case .line(let p): return "L" + pair(p)
            case .quad(let c, let p): return "Q" + pair(c) + " " + pair(p)
            case .cubic(let a, let b, let p): return "C" + pair(a) + " " + pair(b) + " " + pair(p)
            case .close: return "Z"
            }
        }.joined(separator: " ")
    }

    fileprivate mutating func arc(
        from start: Point, to end: Point, radii: Point, rotation: Float,
        large: Bool, sweep: Bool
    ) throws {
        guard start != end else { return }
        var rx = abs(Double(radii.x))
        var ry = abs(Double(radii.y))
        guard rx > 0, ry > 0 else {
            line(to: end)
            return
        }
        let angle = Double(rotation) * .pi / 180
        let c = cos(angle)
        let s = sin(angle)
        let dx = (Double(start.x) - Double(end.x)) / 2
        let dy = (Double(start.y) - Double(end.y)) / 2
        var x = (c * dx + s * dy) / rx
        var y = (-s * dx + c * dy) / ry
        let length = hypot(x, y)
        guard length > 0, length.isFinite else { throw VectorError.invalidGeometry }
        if length > 1 {
            rx *= length
            ry *= length
            x /= length
            y /= length
        }
        let k = (large == sweep ? -1.0 : 1.0) * sqrt(max(0, 1 / (x * x + y * y) - 1))
        let cx = k * y
        let cy = -k * x
        let theta = atan2(y - cy, x - cx)
        var delta = atan2(-y - cy, -x - cx) - theta
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        guard delta.isFinite else { throw VectorError.invalidGeometry }
        let n = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / Double(n)
        let tangent = 4 / 3 * tan(step / 4)
        func at(_ a: Double, _ t: Double) -> Point {
            let u = rx * (cx + cos(a) - t * sin(a))
            let v = ry * (cy + sin(a) + t * cos(a))
            return Point(
                Float(c * u - s * v + Double(start.x) - dx), Float(s * u + c * v + Double(start.y) - dy))
        }
        for i in 0..<n {
            let a = theta + Double(i) * step
            let b = a + step
            try cubic(
                to: i == n - 1 ? end : at(b, 0).checked(),
                control1: at(a, tangent).checked(), control2: at(b, -tangent).checked())
        }
    }
}

private struct PathParser {
    let bytes: [UInt8]
    var cursor = 0
    var next: UInt8 { cursor < bytes.count ? bytes[cursor] : 0 }
    var digit: Bool { next >= 48 && next <= 57 }
    mutating func whitespace() {
        while next == 32 || next == 9 || next == 10 || next == 13 { cursor += 1 }
    }
    mutating func separator() {
        whitespace()
        if next == 44 {
            cursor += 1
            whitespace()
        }
    }
    mutating func number() throws -> Float {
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
        guard let n = Float(String(decoding: bytes[start..<cursor], as: UTF8.self)), n.isFinite else {
            throw VectorError.invalidGeometry
        }
        return n
    }
    mutating func point(_ base: Point) throws -> Point {
        try (base + Point(number(), number())).checked()
    }
    mutating func flag() throws -> Bool {
        separator()
        guard next == 48 || next == 49 else { throw VectorError.invalidGeometry }
        defer { cursor += 1 }
        return next == 49
    }
    mutating func parse() throws -> VectorPath {
        var path = VectorPath()
        var op: Character = " "
        var relative = false
        var current = Point.zero
        var start = Point.zero
        var cubic: Point?
        var quad: Point?
        while true {
            whitespace()
            if cursor == bytes.count { return path }
            if (65...90).contains(next) || (97...122).contains(next) {
                relative = next >= 97
                op = Character(UnicodeScalar(next & 0xdf))
                cursor += 1
            }
            if path.commands.isEmpty && op != "M" { throw VectorError.invalidGeometry }
            let base = relative ? current : .zero
            let oldCubic = cubic
            let oldQuad = quad
            cubic = nil
            quad = nil
            switch op {
            case "M":
                current = try point(base)
                path.move(to: current)
                start = current
                op = "L"
            case "H":
                current = try Point(base.x + number(), current.y).checked()
                path.line(to: current)
            case "V":
                current = try Point(current.x, base.y + number()).checked()
                path.line(to: current)
            case "L":
                current = try point(base)
                path.line(to: current)
            case "C", "S":
                let a = try op == "C" ? point(base) : (current + (current - (oldCubic ?? current))).checked()
                let b = try point(base)
                current = try point(base)
                path.cubic(to: current, control1: a, control2: b)
                cubic = b
            case "Q", "T":
                let a = try op == "Q" ? point(base) : (current + (current - (oldQuad ?? current))).checked()
                current = try point(base)
                path.quad(to: current, control: a)
                quad = a
            case "A":
                let radii = try point(.zero)
                let rotation = try number()
                let large = try flag()
                let sweep = try flag()
                let p = try point(base)
                try path.arc(
                    from: current, to: p, radii: radii, rotation: rotation, large: large, sweep: sweep)
                current = p
            case "Z":
                path.close()
                current = start
                op = " "
            default: throw VectorError.invalidGeometry
            }
        }
    }
}
